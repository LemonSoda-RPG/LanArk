import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppLog } from '../log/AppLog';
import {
  ArchiveIndexPageResult,
  ArchiveIndexPayload,
  ArchiveItem,
  ArchivePagesPayload,
  ArchivePagesResult,
  ArchiveSearchPayload,
  CategoryItem,
  CategoryPayload,
  isTankoubonId,
  MinionJobStatus,
  PageThumbnailJobResult,
  ReaderPage,
  ServerInfo,
  TankChapter,
  TankoubonFullPayload,
  TankoubonListPayload,
  TankoubonPayload
} from '../../domain/model/LanraragiModels';
import { localized } from '../../common/Localization';
import { AbortableRequest, PageImageQueue } from './PageImageQueue';

const REQUEST_TIMEOUT_MS: number = 15_000;
const ARCHIVE_INDEX_TIMEOUT_MS: number = 240_000;
// A single page image should not hold a reader tile for four minutes.
const IMAGE_TIMEOUT_MS: number = 60_000;
// Ceiling for one streamed image, checked as it arrives. The non-stream path is
// capped by the platform, but a stream accumulates until it is told to stop, so
// a wrong URL or a pathological page could otherwise grow without limit.
const MAX_STREAMED_IMAGE_BYTES: number = 64 * 1024 * 1024;

/** Download progress of one image, in bytes. */
export type ImageProgressCallback = (receivedBytes: number, totalBytes: number) => void;

/**
 * One page-image request that can be killed when the document it belongs to goes
 * away.
 *
 * A reader is closed while its page is still being fetched, and a page the server
 * cannot produce never answers at all. The request has to be destroyed rather
 * than left to time out: until it settles it holds the connection and the single
 * preload slot of the queue below, so every page of the next document would wait
 * for an answer that never comes.
 */
class PageImageRequest implements AbortableRequest {
  private readonly request: http.HttpRequest = http.createHttp();
  private aborted: boolean = false;

  raw(): http.HttpRequest {
    return this.request;
  }

  isAborted(): boolean {
    return this.aborted;
  }

  /** Destroys the request; its pending call rejects and unwinds the caller. */
  abort(): void {
    if (this.aborted) {
      return;
    }
    this.aborted = true;
    this.destroy();
  }

  /** Releases the request after it finished on its own. */
  finish(): void {
    this.destroy();
  }

  private destroy(): void {
    try {
      this.request.destroy();
    } catch (error) {
      // Already gone: destroying twice, or after the stack dropped it, is not an
      // error worth surfacing.
    }
  }
}


export class LanraragiApiClient {
  /**
   * Shared by every client instance: the limit is the network, not one reader.
   * A `Swiper` keeps several pages alive, each with its own client, so a
   * per-instance queue would serialise nothing.
   */
  private static readonly pageQueue: PageImageQueue =
    PageImageQueue.create((message: string): void => {
      AppLog.detail('queue', message);
    });
  /** In-memory cache of resolved single-archive page lists for the current session. */
  private static readonly archivePagesCache: Map<string, Array<ReaderPage>> =
    new Map<string, Array<ReaderPage>>();
  private static readonly ARCHIVE_PAGES_CACHE_LIMIT: number = 200;

  /**
   * Kills every page request a reader left behind, and drops the rest.
   *
   * Called when a document is opened and when one is closed. The queue is shared
   * by every reader, so a request belonging to the document just left would
   * otherwise keep its single preload slot and stall the one being opened.
   */
  static abortPageImageRequests(): void {
    LanraragiApiClient.pageQueue.reset();
  }
  private readonly baseUrl: string;
  private readonly apiKey: string;

  constructor(serverUrl: string, apiKey: string) {
    this.baseUrl = LanraragiApiClient.normalizeServerUrl(serverUrl);
    this.apiKey = apiKey;
  }

  static normalizeServerUrl(serverUrl: string): string {
    let normalized: string = serverUrl.trim();
    if (!normalized.startsWith('http://') && !normalized.startsWith('https://')) {
      throw new Error(localized('服务器地址必须以 http:// 或 https:// 开头'));
    }
    if (normalized.indexOf('\\') >= 0 || normalized.indexOf('?') >= 0 ||
      normalized.indexOf('#') >= 0 || /\s/.test(normalized)) {
      throw new Error(localized('服务器地址包含非法字符', 'Server address contains invalid characters'));
    }
    const schemeEnd: number = normalized.indexOf('://');
    const rest: string = normalized.substring(schemeEnd + 3);
    const slashIndex: number = rest.indexOf('/');
    const authority: string = slashIndex >= 0 ? rest.substring(0, slashIndex) : rest;
    if (authority.length === 0 || authority.indexOf('@') >= 0) {
      throw new Error(localized('请输入完整的服务器地址'));
    }
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.length <= schemeEnd + 3) {
      throw new Error(localized('请输入完整的服务器地址'));
    }
    return normalized;
  }

  async fetchServerInfo(): Promise<ServerInfo> {
    AppLog.detail('http', `GET ${this.baseUrl}/api/info`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(`${this.baseUrl}/api/info`, {
        method: http.RequestMethod.GET,
        header: this.requestHeaders('application/json'),
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS
      });

      if (response.responseCode !== 200) {
        // 401 and 403 are the ones people run into, and they point at the saved
        // key rather than at the network: the server answered and refused.
        const status: string = `${response.responseCode}`;
        const refused: boolean = status === '401' || status === '403';
        throw new Error(`${localized('服务器返回 HTTP')} ${status}` +
          (refused ? localized('（API Key 不正确或无权限）', ' (wrong API key or no permission)') : ''));
      }
      if (typeof response.result !== 'string') {
        throw new Error(localized('服务器返回了无法识别的数据'));
      }
      const info: ServerInfo = ServerInfo.fromJson(response.result);
      AppLog.info('http', `info ok name="${info.name}" version=${info.version} ` +
        `tracksProgress=${info.serverTracksProgress}`);
      return info;
    } catch (error) {
      AppLog.error('http', `info failed: ${AppLog.describe(error)}`);
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(localized('网络请求失败，请检查服务器地址和网络状态'));
    } finally {
      request.destroy();
    }
  }

  async fetchArchiveIndex(): Promise<Array<ArchiveItem>> {
    AppLog.detail('http', `GET ${this.baseUrl}/api/archives`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(`${this.baseUrl}/api/archives`, {
        method: http.RequestMethod.GET,
        header: this.requestHeaders('application/json'),
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: ARCHIVE_INDEX_TIMEOUT_MS
      });

      if (response.responseCode < 200 || response.responseCode >= 300) {
        throw new Error(`${localized('档案索引请求返回 HTTP')} ${response.responseCode}`);
      }
      if (typeof response.result !== 'string') {
        throw new Error(localized('档案索引格式无法识别'));
      }
      const archives: Array<ArchiveItem> = ArchiveItem.listFromJson(response.result);
      AppLog.detail('http', `index ok: ${archives.length} archives, ` +
        `${response.result.length} bytes`);
      return archives;
    } catch (error) {
      AppLog.error('http', `index failed: ${AppLog.describe(error)}`);
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(localized('档案索引加载失败'));
    } finally {
      request.destroy();
    }
  }

  /**
   * One page of the library listing, driven entirely by server-side parameters.
   *
   * The server pages by its own `archives_per_page` setting and ignores a larger
   * `length`, so a batch arrives with whatever it decides to send; the caller
   * asks again from the new offset until `total` is reached.
   *
   * Ordering, filtering and text search all happen on the server, which is what
   * lets the client hold only the pages it has loaded: a local sort or search
   * over a partial list would give answers that depend on how far the user has
   * scrolled.
   */
  async fetchArchiveIndexPage(start: number, length: number, sortBy: string,
    descending: boolean, filter: string, categoryId: string): Promise<ArchiveIndexPageResult> {
    let path: string =
      `/api/search?start=${start}&length=${length}&sortby=${encodeURIComponent(sortBy)}` +
      `&order=${descending ? 'desc' : 'asc'}`;
    if (filter.length > 0) {
      path += `&filter=${encodeURIComponent(filter)}`;
    }
    if (categoryId.length > 0) {
      path += `&category=${encodeURIComponent(categoryId)}`;
    }
    AppLog.detail('http', `GET ${path}`);
    const responseText: string = await this.fetchJsonText(path, localized('档案索引'));
    const payload: ArchiveSearchPayload = JSON.parse(responseText) as ArchiveSearchPayload;
    const archives: Array<ArchiveItem> = ArchiveItem.listFromPayloads(payload.data);
    AppLog.detail('http',
      `index page: ${archives.length} at ${start}, total ${payload.recordsTotal}`);
    return new ArchiveIndexPageResult(archives, payload.recordsTotal);
  }

  /**
   * A random sample of the library.
   *
   * The server picks these out of the full result of the same search engine, so
   * the sample covers everything the filter matches rather than a page of it.
   * Each call returns a fresh draw.
   */
  async fetchRandomArchives(count: number, categoryId: string,
    filter: string): Promise<Array<ArchiveItem>> {
    let path: string = `/api/search/random?count=${count}`;
    if (categoryId.length > 0) {
      path += `&category=${encodeURIComponent(categoryId)}`;
    }
    if (filter.length > 0) {
      path += `&filter=${encodeURIComponent(filter)}`;
    }
    AppLog.detail('http', `GET ${path}`);
    const responseText: string = await this.fetchJsonText(path, localized('随机档案'));
    const payload: ArchiveSearchPayload = JSON.parse(responseText) as ArchiveSearchPayload;
    return ArchiveItem.listFromPayloads(payload.data);
  }

  async fetchArchiveThumbnail(
    archiveId: string,
    page: number = 0,
    abortable: boolean = false
  ): Promise<ArrayBuffer | undefined> {
    // A tankoubon has no archive file; its thumbnail is served by the tank endpoint.
    const path: string = isTankoubonId(archiveId) ?
      `/api/tankoubons/${encodeURIComponent(archiveId)}/thumbnail?no_fallback=true` :
      `/api/archives/${encodeURIComponent(archiveId)}/thumbnail?no_fallback=true&page=${page}`;
    return this.fetchImage(this.baseUrl + path, archiveId, page, undefined, false, abortable);
  }

  /**
   * Fetches a single page thumbnail directly without waiting on the single-slot
   * full-page preload queue, so the reader thumbnail grid populates smoothly.
   * Returns `undefined` when the server answers HTTP 202 (still generating).
   */
  async fetchPageThumbnailFast(
    archiveId: string,
    oneBasedPage: number
  ): Promise<ArrayBuffer | undefined> {
    const page: number = Math.max(Math.floor(oneBasedPage), 1);
    const url: string =
      `${this.baseUrl}/api/archives/${encodeURIComponent(archiveId)}/thumbnail?no_fallback=true&page=${page}`;
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        header: this.requestHeaders('image/*'),
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        usingCache: false,
        maxLimit: 16 * 1024 * 1024,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS
      });
      if (response.responseCode === 202) {
        return undefined;
      }
      if (response.responseCode < 200 || response.responseCode >= 300) {
        throw new Error(`HTTP ${response.responseCode}`);
      }
      if (!(response.result instanceof ArrayBuffer) || response.result.byteLength === 0) {
        throw new Error('non-binary thumbnail response');
      }
      return response.result;
    } catch (error) {
      if (error instanceof Error) {
        throw error;
      }
      throw new Error(localized('加载缩略图失败', 'Failed to load thumbnail'));
    } finally {
      request.destroy();
    }
  }

  async fetchArchiveMetadata(archiveId: string): Promise<ArchiveItem> {
    const path: string = `/api/archives/${encodeURIComponent(archiveId)}/metadata`;
    const responseText: string = await this.fetchJsonText(path, localized('档案元数据'));
    const payload: ArchiveIndexPayload = JSON.parse(responseText) as ArchiveIndexPayload;
    return new ArchiveItem(payload);
  }

  async addArchiveTocEntry(
    archiveId: string,
    oneBasedPage: number,
    title: string
  ): Promise<void> {
    const page: number = Math.max(Math.floor(oneBasedPage), 1);
    const trimmedTitle: string = title.trim();
    if (trimmedTitle.length === 0) {
      throw new Error(localized('请输入章节标题'));
    }
    const path: string =
      `/api/archives/${encodeURIComponent(archiveId)}/toc?page=${page}&title=${encodeURIComponent(trimmedTitle)}`;
    await this.requestJsonOperation(http.RequestMethod.PUT, path, localized('添加目录'));
  }

  async removeArchiveTocEntry(archiveId: string, oneBasedPage: number): Promise<void> {
    const page: number = Math.max(Math.floor(oneBasedPage), 1);
    const path: string = `/api/archives/${encodeURIComponent(archiveId)}/toc?page=${page}`;
    await this.requestJsonOperation(http.RequestMethod.DELETE, path, localized('删除目录'));
  }

  async queueArchivePageThumbnails(
    archiveId: string,
    force: boolean = false
  ): Promise<PageThumbnailJobResult> {
    const path: string =
      `/api/archives/${encodeURIComponent(archiveId)}/files/thumbnails?force=${force ? 'true' : 'false'}`;
    AppLog.detail('http', `POST ${path}`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(this.baseUrl + path, {
        method: http.RequestMethod.POST,
        header: this.requestHeaders('application/json'),
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS
      });
      if (response.responseCode === 200) {
        return new PageThumbnailJobResult(0, true);
      }
      if (response.responseCode === 202) {
        let jobId: number = 0;
        if (typeof response.result === 'string' && response.result.trim().length > 0) {
          try {
            const payload: Record<string, Object> =
              JSON.parse(response.result) as Record<string, Object>;
            const rawJob: Object | undefined = payload['job'];
            if (typeof rawJob === 'number') {
              jobId = rawJob;
            } else if (typeof rawJob === 'string') {
              const parsed: number = Number.parseInt(rawJob, 10);
              if (!Number.isNaN(parsed)) {
                jobId = parsed;
              }
            }
          } catch (parseError) {
            // Fall through with jobId 0.
          }
        }
        return new PageThumbnailJobResult(jobId, false);
      }
      throw new Error(this.httpStatusError(localized('生成页面缩略图'), response.responseCode));
    } catch (error) {
      if (error instanceof Error) {
        throw error;
      }
      throw new Error(localized('生成页面缩略图失败', 'Failed to queue page thumbnails'));
    } finally {
      request.destroy();
    }
  }

  async fetchMinionJobStatus(jobId: number): Promise<MinionJobStatus> {
    const path: string = `/api/minion/${Math.floor(jobId)}`;
    const responseText: string = await this.fetchJsonText(path, localized('后台任务状态'));
    const payload: Record<string, Object> = JSON.parse(responseText) as Record<string, Object>;
    const state: string = typeof payload['state'] === 'string' ? payload['state'] as string : '';
    const task: string = typeof payload['task'] === 'string' ? payload['task'] as string : '';
    const error: string = typeof payload['error'] === 'string' ? payload['error'] as string : '';
    return new MinionJobStatus(state, task, error);
  }

  async fetchCategories(): Promise<Array<CategoryItem>> {
    const responseText: string = await this.fetchJsonText('/api/categories', localized('分类列表'));
    return CategoryItem.listFromJson(responseText);
  }

  async fetchArchiveCategories(archiveId: string): Promise<Array<CategoryItem>> {
    const path: string = `/api/archives/${encodeURIComponent(archiveId)}/categories`;
    const responseText: string = await this.fetchJsonText(path, localized('档案所属分类'));
    const payload: Record<string, Object> = JSON.parse(responseText) as Record<string, Object>;
    const rawList: Object | undefined = payload['categories'];
    if (Array.isArray(rawList)) {
      return CategoryItem.listFromPayloads(rawList as Array<CategoryPayload>);
    }
    return [];
  }

  async createCategory(
    name: string,
    search: string = '',
    pinned: boolean = false
  ): Promise<string> {
    const trimmedName: string = name.trim();
    if (trimmedName.length === 0) {
      throw new Error(localized('请输入分类名称'));
    }
    const fields: Array<string> = [
      `name=${encodeURIComponent(trimmedName)}`,
      `pinned=${pinned ? 'true' : 'false'}`
    ];
    const trimmedSearch: string = search.trim();
    if (trimmedSearch.length > 0) {
      fields.push(`search=${encodeURIComponent(trimmedSearch)}`);
    }
    const payload: Record<string, Object> = await this.requestJsonOperation(
      http.RequestMethod.PUT,
      '/api/categories',
      localized('创建分类'),
      fields.join('&')
    );
    const createdId: Object | undefined = payload['category_id'];
    return typeof createdId === 'string' ? createdId : '';
  }

  async updateCategory(
    categoryId: string,
    name: string,
    search: string = '',
    pinned: boolean = false
  ): Promise<void> {
    const trimmedName: string = name.trim();
    if (trimmedName.length === 0) {
      throw new Error(localized('请输入分类名称'));
    }
    const fields: Array<string> = [
      `name=${encodeURIComponent(trimmedName)}`,
      `pinned=${pinned ? 'true' : 'false'}`
    ];
    const trimmedSearch: string = search.trim();
    if (trimmedSearch.length > 0) {
      fields.push(`search=${encodeURIComponent(trimmedSearch)}`);
    }
    await this.requestJsonOperation(
      http.RequestMethod.PUT,
      `/api/categories/${encodeURIComponent(categoryId)}`,
      localized('更新分类'),
      fields.join('&')
    );
  }

  async deleteCategory(categoryId: string): Promise<void> {
    await this.requestJsonOperation(
      http.RequestMethod.DELETE,
      `/api/categories/${encodeURIComponent(categoryId)}`,
      localized('删除分类')
    );
  }

  async addArchiveToCategory(categoryId: string, archiveId: string): Promise<void> {
    const path: string =
      `/api/categories/${encodeURIComponent(categoryId)}/${encodeURIComponent(archiveId)}`;
    await this.requestJsonOperation(http.RequestMethod.PUT, path, localized('加入分类'));
  }

  async removeArchiveFromCategory(categoryId: string, archiveId: string): Promise<void> {
    const path: string =
      `/api/categories/${encodeURIComponent(categoryId)}/${encodeURIComponent(archiveId)}`;
    await this.requestJsonOperation(http.RequestMethod.DELETE, path, localized('移出分类'));
  }

  async fetchBookmarkLink(): Promise<string> {
    const responseText: string =
      await this.fetchJsonText('/api/categories/bookmark_link', localized('收藏夹配置'));
    const payload: Record<string, Object> = JSON.parse(responseText) as Record<string, Object>;
    const categoryId: Object | undefined = payload['category_id'];
    return typeof categoryId === 'string' ? categoryId : '';
  }

  async setBookmarkLink(categoryId: string): Promise<void> {
    const path: string = `/api/categories/bookmark_link/${encodeURIComponent(categoryId)}`;
    await this.requestJsonOperation(http.RequestMethod.PUT, path, localized('绑定收藏夹'));
  }

  async clearBookmarkLink(): Promise<void> {
    await this.requestJsonOperation(
      http.RequestMethod.DELETE,
      '/api/categories/bookmark_link',
      localized('取消收藏夹绑定')
    );
  }

  async fetchArchivesForCategory(categoryId: string): Promise<Array<ArchiveItem>> {
    const category: string = encodeURIComponent(categoryId);
    const path: string =
      `/api/search?category=${category}&start=-1&sortby=title&order=asc`;
    const responseText: string = await this.fetchJsonText(path, localized('分类档案'));
    const payload: ArchiveSearchPayload =
      JSON.parse(responseText) as ArchiveSearchPayload;
    return ArchiveItem.listFromPayloads(payload.data);
  }

  async fetchArchivePages(archiveId: string): Promise<Array<ReaderPage>> {
    const result: ArchivePagesResult = await this.fetchArchivePagesResult(archiveId);
    return result.pages;
  }

  /**
   * Asks for an archive's page list, keeping the extraction job.
   *
   * LANraragi extracts an archive on demand: the first request for one that is
   * not ready returns an empty list plus a Minion job. Callers that want to wait
   * for it need that job id, which the plain `fetchArchivePages` drops.
   */
  async fetchArchivePagesResult(archiveId: string): Promise<ArchivePagesResult> {
    return this.fetchArchivePagesResultAt(archiveId, 0);
  }

  private async fetchArchivePagesResultAt(archiveId: string,
    depth: number): Promise<ArchivePagesResult> {
    if (isTankoubonId(archiveId)) {
      return this.fetchTankoubonPagesResult(archiveId, depth);
    }
    const cacheKey: string = `${this.baseUrl}|${archiveId}`;
    const cached: Array<ReaderPage> | undefined =
      LanraragiApiClient.archivePagesCache.get(cacheKey);
    if (cached !== undefined && cached.length > 0) {
      return new ArchivePagesResult(cached.slice(), 0);
    }
    const encodedId: string = encodeURIComponent(archiveId);
    AppLog.detail('http', `GET /api/archives/${encodedId}/files`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse =
        await request.request(`${this.baseUrl}/api/archives/${encodedId}/files`, {
          method: http.RequestMethod.GET,
          header: this.requestHeaders('application/json'),
          expectDataType: http.HttpDataType.STRING,
          usingCache: false,
          maxLimit: 16 * 1024 * 1024,
          connectTimeout: REQUEST_TIMEOUT_MS,
          readTimeout: ARCHIVE_INDEX_TIMEOUT_MS
        });
      if (response.responseCode < 200 || response.responseCode >= 300) {
        throw new Error(`${localized('页面列表请求返回 HTTP')} ${response.responseCode}`);
      }
      if (typeof response.result !== 'string') {
        throw new Error(localized('页面列表格式无法识别'));
      }
      const payload: ArchivePagesPayload =
        JSON.parse(response.result) as ArchivePagesPayload;
      const pages: Array<ReaderPage> = (payload.pages ?? []).map(
        (path: string, index: number) => {
          return new ReaderPage(path, index + 1);
        });
      const jobId: number = typeof payload.job === 'number' ? payload.job : 0;
      if (pages.length > 0 && jobId === 0) {
        if (LanraragiApiClient.archivePagesCache.size >= LanraragiApiClient.ARCHIVE_PAGES_CACHE_LIMIT) {
          const firstEntry: IteratorResult<string> =
            LanraragiApiClient.archivePagesCache.keys().next();
          if (!firstEntry.done) {
            LanraragiApiClient.archivePagesCache.delete(firstEntry.value);
          }
        }
        LanraragiApiClient.archivePagesCache.set(cacheKey, pages.slice());
      }
      AppLog.detail('http', `pages ok: ${pages.length} pages, job=${jobId}`);
      return new ArchivePagesResult(pages, jobId);
    } catch (error) {
      AppLog.error('http', `pages failed for ${archiveId}: ${AppLog.describe(error)}`);
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(localized('获取档案页面失败'));
    } finally {
      request.destroy();
    }
  }

  /** Raw tankoubon records (including contained archive IDs) for management UIs. */
  async fetchTankoubonRecords(): Promise<Array<TankoubonPayload>> {
    AppLog.detail('http', 'GET /api/tankoubons?page=-1');
    const responseText: string = await this.fetchJsonText(
      '/api/tankoubons?page=-1',
      localized('单行本列表', 'Tankoubons')
    );
    const payload: TankoubonListPayload = JSON.parse(responseText) as TankoubonListPayload;
    return payload.result ?? [];
  }

  /** Lists all tankoubons on the server as browsable ArchiveItem cards. */
  async fetchAllTankoubons(): Promise<Array<ArchiveItem>> {
    const list: Array<TankoubonPayload> = await this.fetchTankoubonRecords();
    const enriched: Array<TankoubonPayload> = list.slice();
    let nextIndex: number = 0;
    const workerCount: number = Math.min(6, enriched.length);
    const workers: Array<Promise<void>> = [];
    for (let worker: number = 0; worker < workerCount; worker += 1) {
      workers.push((async (): Promise<void> => {
        while (true) {
          const index: number = nextIndex;
          nextIndex += 1;
          if (index >= enriched.length) {
            return;
          }
          const tank: TankoubonPayload = enriched[index];
          const hasPageCount: boolean = typeof tank.pagecount === 'number' && tank.pagecount > 0;
          const hasArchives: boolean = Array.isArray(tank.archives) && tank.archives.length > 0;
          if (!hasPageCount && hasArchives) {
            try {
              enriched[index] = await this.fetchTankoubonPayload(tank.id);
            } catch (error) {
              // Keep the basic record if full detail fails for one tankoubon.
            }
          }
        }
      })());
    }
    await Promise.all(workers);

    return enriched.map((tank: TankoubonPayload): ArchiveItem => {
      let pageCount: number = typeof tank.pagecount === 'number' ? Math.max(tank.pagecount, 0) : 0;
      if (pageCount === 0 && Array.isArray(tank.full_data)) {
        for (let i: number = 0; i < tank.full_data.length; i += 1) {
          pageCount += Math.max(tank.full_data[i].pagecount ?? 0, 0);
        }
      }
      const archivePayload: ArchiveIndexPayload = {
        arcid: tank.id,
        extension: 'tank',
        isnew: false,
        tags: tank.tags ?? '',
        summary: tank.summary ?? '',
        title: (tank.name !== undefined && tank.name.length > 0) ? tank.name : tank.id,
        pagecount: pageCount,
        progress: typeof tank.progress === 'number' ? Math.max(tank.progress, 0) : 0,
        archive_count: Array.isArray(tank.archives) ? tank.archives.length : 0
      };
      return new ArchiveItem(archivePayload);
    });
  }

  async createTankoubon(name: string): Promise<string> {
    const trimmedName: string = name.trim();
    if (trimmedName.length === 0) {
      throw new Error(localized('请输入单行本名称', 'Please enter a tankoubon name'));
    }
    const path: string = `/api/tankoubons?name=${encodeURIComponent(trimmedName)}`;
    const payload: Record<string, Object> = await this.requestJsonOperation(
      http.RequestMethod.PUT,
      path,
      localized('创建单行本', 'Create tankoubon')
    );
    const createdId: Object | undefined = payload['tankoubon_id'];
    return typeof createdId === 'string' ? createdId : '';
  }

  async addArchiveToTankoubon(tankoubonId: string, archiveId: string): Promise<void> {
    const path: string =
      `/api/tankoubons/${encodeURIComponent(tankoubonId)}/${encodeURIComponent(archiveId)}`;
    await this.requestJsonOperation(
      http.RequestMethod.PUT,
      path,
      localized('加入单行本', 'Add to tankoubon')
    );
  }

  async removeArchiveFromTankoubon(tankoubonId: string, archiveId: string): Promise<void> {
    const path: string =
      `/api/tankoubons/${encodeURIComponent(tankoubonId)}/${encodeURIComponent(archiveId)}`;
    await this.requestJsonOperation(
      http.RequestMethod.DELETE,
      path,
      localized('移出单行本', 'Remove from tankoubon')
    );
  }

  private async fetchTankoubonPayload(tankId: string): Promise<TankoubonPayload> {
    AppLog.detail('http', `GET /api/tankoubons/${tankId}/full`);
    const responseText: string = await this.fetchJsonText(
      `/api/tankoubons/${encodeURIComponent(tankId)}/full?page=-1`,
      localized('单行本', 'Tankoubon')
    );
    const payload: TankoubonFullPayload = JSON.parse(responseText) as TankoubonFullPayload;
    const tank: TankoubonPayload | undefined = payload.result;
    if (tank === undefined) {
      throw new Error(localized('单行本数据格式无法识别', 'The tankoubon data could not be parsed'));
    }
    return tank;
  }

  /**
   * A tankoubon's sub-archives with their page ranges, without downloading the
   * page lists. The info page uses this to offer a jump target per archive.
   */
  async fetchTankoubonChapters(tankId: string): Promise<Array<TankChapter>> {
    const tank: TankoubonPayload = await this.fetchTankoubonPayload(tankId);
    const archiveIds: Array<string> = tank.archives ?? [];
    if (archiveIds.length === 0) {
      throw new Error(localized('单行本不包含任何档案', 'The tankoubon contains no archives'));
    }
    const fullData: Array<ArchiveIndexPayload> = tank.full_data ?? [];
    const chapters: Array<TankChapter> = [];
    let startPage: number = 1;
    for (let index: number = 0; index < archiveIds.length; index += 1) {
      const archiveId: string = archiveIds[index];
      const meta: ArchiveIndexPayload | undefined =
        index < fullData.length ? fullData[index] : undefined;
      const title: string = meta !== undefined && meta.title.length > 0 ?
        meta.title : archiveId;
      const pageCount: number = meta === undefined ? 0 : Math.max(meta.pagecount, 0);
      chapters.push(new TankChapter(archiveId, title, pageCount, startPage));
      startPage += pageCount;
    }
    return chapters;
  }

  private async fetchTankoubonPagesResult(tankId: string,
    depth: number): Promise<ArchivePagesResult> {
    if (depth >= 3) {
      throw new Error(localized('单行本嵌套层级过深', 'Tankoubons are nested too deeply'));
    }
    const tank: TankoubonPayload = await this.fetchTankoubonPayload(tankId);
    const archiveIds: Array<string> = tank.archives ?? [];
    if (archiveIds.length === 0) {
      throw new Error(localized('单行本不包含任何档案', 'The tankoubon contains no archives'));
    }
    const fullData: Array<ArchiveIndexPayload> = tank.full_data ?? [];
    const results: Array<ArchivePagesResult> =
      new Array<ArchivePagesResult>(archiveIds.length);
    let nextIndex: number = 0;
    const workerCount: number = Math.min(6, archiveIds.length);
    const workers: Array<Promise<void>> = [];
    for (let worker: number = 0; worker < workerCount; worker += 1) {
      workers.push((async (): Promise<void> => {
        while (true) {
          const index: number = nextIndex;
          nextIndex += 1;
          if (index >= archiveIds.length) {
            return;
          }
          results[index] =
            await this.fetchArchivePagesResultAt(archiveIds[index], depth + 1);
        }
      })());
    }
    await Promise.all(workers);

    let preparingJob: number = 0;
    for (let index: number = 0; index < results.length; index += 1) {
      if (results[index] !== undefined && results[index].isPreparing) {
        preparingJob = results[index].jobId;
        break;
      }
    }
    if (preparingJob > 0) {
      return new ArchivePagesResult([], preparingJob);
    }

    const pages: Array<ReaderPage> = [];
    const chapters: Array<TankChapter> = [];
    for (let index: number = 0; index < archiveIds.length; index += 1) {
      const archiveId: string = archiveIds[index];
      const result: ArchivePagesResult = results[index];
      const meta: ArchiveIndexPayload | undefined =
        index < fullData.length ? fullData[index] : undefined;
      const title: string = meta !== undefined && meta.title.length > 0 ?
        meta.title : archiveId;
      const startPage: number = pages.length + 1;
      chapters.push(new TankChapter(archiveId, title, result.pages.length, startPage));
      for (let pageIndex: number = 0; pageIndex < result.pages.length;
        pageIndex += 1) {
        pages.push(new ReaderPage(result.pages[pageIndex].path, pages.length + 1));
      }
    }
    AppLog.detail('http',
      `tank pages ok: ${pages.length} pages from ${archiveIds.length} archives`);
    return new ArchivePagesResult(pages, 0, chapters);
  }

  /**
   * Fetches one page of an archive.
   *
   * `abortable` is set by the reader, which kills the request when its document
   * is closed or replaced. Downloads leave it off: they are not tied to a
   * document that is open, and must survive the reader being closed.
   */
  async fetchArchivePage(
    page: ReaderPage,
    archiveId: string,
    onProgress?: ImageProgressCallback,
    priority: boolean = false,
    abortable: boolean = false
  ): Promise<ArrayBuffer | undefined> {
    return this.fetchImage(
      this.resolveArchivePageUrl(page.path),
      archiveId,
      page.pageNumber,
      onProgress,
      priority,
      abortable
    );
  }

  async updateArchiveProgress(archiveId: string, oneBasedPageNumber: number): Promise<void> {
    const resource: string = isTankoubonId(archiveId) ? 'tankoubons' : 'archives';
    const encodedId: string = encodeURIComponent(archiveId);
    const safePage: number = Math.max(Math.floor(oneBasedPageNumber), 1);
    const maxAttempts: number = 3;
    for (let attempt: number = 1; attempt <= maxAttempts; attempt += 1) {
      const request: http.HttpRequest = http.createHttp();
      try {
        const response: http.HttpResponse = await request.request(
          `${this.baseUrl}/api/${resource}/${encodedId}/progress/${safePage}`,
          {
            method: http.RequestMethod.PUT,
            header: this.requestHeaders(''),
            expectDataType: http.HttpDataType.STRING,
            usingCache: false,
            connectTimeout: REQUEST_TIMEOUT_MS,
            readTimeout: REQUEST_TIMEOUT_MS
          }
        );
        if (response.responseCode === 423 && attempt < maxAttempts) {
          await new Promise<void>((resolve: () => void) => {
            setTimeout(() => resolve(), 150 * attempt);
          });
          continue;
        }
        if (response.responseCode < 200 || response.responseCode >= 300) {
          AppLog.warn('http', `progress PUT ${encodedId}/${safePage} -> HTTP ${response.responseCode}`);
          throw new Error(`${localized('阅读进度同步返回 HTTP')} ${response.responseCode}`);
        }
        AppLog.detail('http', `progress PUT ${encodedId}/${safePage} ok`);
        return;
      } catch (error) {
        if (error instanceof Error && error.message.length > 0) {
          throw error;
        }
        throw new Error(localized('同步阅读进度失败'));
      } finally {
        request.destroy();
      }
    }
  }

  /**
   * Registers one 1-based page of an archive or tankoubon as its new cover
   * thumbnail on the server (`PUT /api/archives/:id/thumbnail?page=N` or
   * `PUT /api/tankoubons/:id/thumbnail?page=N`).
   */
  async updateArchiveThumbnail(archiveId: string, oneBasedPageNumber: number): Promise<void> {
    if (archiveId.length === 0) {
      throw new Error(localized('缺少档案 ID', 'The archive ID is missing'));
    }
    const page: number = Math.max(Math.floor(oneBasedPageNumber), 1);
    const resource: string = isTankoubonId(archiveId) ? 'tankoubons' : 'archives';
    const url: string =
      `${this.baseUrl}/api/${resource}/${encodeURIComponent(archiveId)}/thumbnail?page=${page}`;
    AppLog.info('http', `PUT /api/${resource}/${archiveId}/thumbnail?page=${page}`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.PUT,
        header: this.requestHeaders('application/json'),
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: IMAGE_TIMEOUT_MS
      });
      if (response.responseCode < 200 || response.responseCode >= 300) {
        const status: string = `${response.responseCode}`;
        const refused: boolean = status === '401' || status === '403';
        AppLog.warn('http', `thumbnail PUT ${resource}/${archiveId} page=${page} -> HTTP ${status}`);
        throw new Error(`${localized('设置封面返回 HTTP')} ${status}` +
          (refused ? localized('（API Key 不正确或无权限）', ' (wrong API key or no permission)') : ''));
      }
      if (typeof response.result === 'string' && response.result.trim().length > 0) {
        try {
          const payload: Record<string, Object> =
            JSON.parse(response.result) as Record<string, Object>;
          if (payload['success'] === 0) {
            const serverError: Object | undefined = payload['error'];
            if (typeof serverError === 'string' && serverError.length > 0) {
              throw new Error(serverError);
            }
            throw new Error(localized('更新封面失败'));
          }
        } catch (parseError) {
          if (parseError instanceof Error && parseError.message.length > 0 &&
            !(parseError instanceof SyntaxError)) {
            throw parseError;
          }
        }
      }
      AppLog.info('http', `thumbnail PUT ${resource}/${archiveId} page=${page} ok`);
    } catch (error) {
      AppLog.error('http', `thumbnail PUT ${resource}/${archiveId} failed: ${AppLog.describe(error)}`);
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(localized('更新封面失败'));
    } finally {
      request.destroy();
    }
  }

  async deleteArchive(archiveId: string): Promise<void> {
    if (archiveId.length === 0) {
      throw new Error(localized('缺少要删除的档案 ID'));
    }
    // Deleting from the server cannot be undone, so the attempt, the outcome and
    // the status are all recorded: a report of "it deleted the wrong thing" or
    // "it said deleted but the archive is still there" needs them.
    const resource: string = isTankoubonId(archiveId) ? 'tankoubons' : 'archives';
    AppLog.warn('http', `DELETE /api/${resource}/${archiveId} (server-side delete requested)`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(
        `${this.baseUrl}/api/${resource}/${encodeURIComponent(archiveId)}`,
        {
          method: http.RequestMethod.DELETE,
          header: this.requestHeaders('application/json'),
          expectDataType: http.HttpDataType.STRING,
          usingCache: false,
          connectTimeout: REQUEST_TIMEOUT_MS,
          readTimeout: ARCHIVE_INDEX_TIMEOUT_MS
        }
      );
      if (response.responseCode < 200 || response.responseCode >= 300) {
        AppLog.error('http', `DELETE ${archiveId} -> HTTP ${response.responseCode}`);
        throw new Error(`${localized('删除档案返回 HTTP')} ${response.responseCode}`);
      }
      AppLog.warn('http', `DELETE ${archiveId} -> HTTP ${response.responseCode} (deleted on server)`);
    } catch (error) {
      AppLog.error('http', `DELETE ${archiveId} failed: ${AppLog.describe(error)}`);
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(localized('删除档案失败'));
    } finally {
      request.destroy();
    }
  }

  /**
   * Fetches one image.
   *
   * `priority` marks the page the user is reading: it skips the download queue
   * entirely. Everything else waits its turn, so preloading stays sequential and
   * never competes with the page on screen.
   *
   * `abortable` marks a request that belongs to the reader. The reader kills it
   * when its document is closed or another one is opened, so a page the server
   * never answers cannot hold the queue for the next document.
   */
  private async fetchImage(
    imageUrl: string,
    archiveId: string = '',
    pageNumber: number = 0,
    onProgress?: ImageProgressCallback,
    priority: boolean = false,
    abortable: boolean = false
  ): Promise<ArrayBuffer | undefined> {
    const queue: PageImageQueue = LanraragiApiClient.pageQueue;
    const ticket: number = await queue.acquire(priority);
    if (ticket < 0) {
      // The document that asked for this page was left while it waited.
      return undefined;
    }
    const pending: PageImageRequest = new PageImageRequest();
    try {
      if (abortable) {
        queue.trackRequest(ticket, pending);
      }
      return await this.requestImage(pending, imageUrl, archiveId, pageNumber, onProgress);
    } catch (error) {
      if (pending.isAborted()) {
        // Killed on purpose when its document went away, which is not a failure.
        AppLog.detail('queue', `page image ${ticket} killed with the document it belonged to`);
        return undefined;
      }
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(localized('图片加载失败'));
    } finally {
      queue.untrackRequest(ticket);
      queue.release(ticket, priority);
      pending.finish();
    }
  }

  private async requestImage(
    pending: PageImageRequest,
    imageUrl: string,
    archiveId: string,
    pageNumber: number,
    onProgress?: ImageProgressCallback
  ): Promise<ArrayBuffer | undefined> {
    const request: http.HttpRequest = pending.raw();
    const headers: Record<string, string> =
      this.imageHeaders(imageUrl, archiveId, pageNumber);
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: headers,
      expectDataType: http.HttpDataType.ARRAY_BUFFER,
      // The app keeps its own deterministic disk cache, so an independent HTTP
      // cache would only add a second, uninvalidatable copy of each page.
      usingCache: false,
      connectTimeout: REQUEST_TIMEOUT_MS,
      readTimeout: IMAGE_TIMEOUT_MS
    };
    try {
      // `dataReceiveProgress` is not delivered for this kind of response, so a
      // caller that needs progress reads the body as a stream instead. The two
      // paths are otherwise the same request.
      if (onProgress !== undefined) {
        return await this.fetchImageStream(request, imageUrl, options, onProgress);
      }
      const response: http.HttpResponse = await request.request(imageUrl, options);
      if (response.responseCode === 202) {
        AppLog.detail('http', `${imageUrl} -> HTTP 202 (not generated yet)`);
        return undefined;
      }
      if (response.responseCode < 200 || response.responseCode >= 300) {
        AppLog.error('http', `${imageUrl} -> HTTP ${response.responseCode}`);
        throw new Error(`${localized('图片请求返回 HTTP')} ${response.responseCode}`);
      }
      if (!(response.result instanceof ArrayBuffer)) {
        AppLog.error('http', `${imageUrl} returned a non-binary body`);
        throw new Error(localized('图片数据格式无法识别'));
      }
      AppLog.detail('http', `${imageUrl} -> HTTP ${response.responseCode}, ` +
        `${response.result.byteLength} bytes`);
      return response.result;
    } catch (error) {
      if (pending.isAborted()) {
        // The request was destroyed on purpose; the caller reports it as a
        // cancellation rather than as a failed page.
        throw new Error(localized('页面请求已取消', 'The page request was cancelled'));
      }
      // A message raised by this client is already user-facing; anything else —
      // a `BusinessError` from the network stack, or an SDK error — keeps its
      // code so the failure can be told apart from the others.
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      AppLog.error('http', `${imageUrl} failed: ${AppLog.describe(error)}`);
      throw new Error(this.networkErrorMessage(error, localized('图片加载失败')));
    } finally {
      // Listeners are removed before the caller destroys the request; the stream
      // path registers them per call, and they would otherwise keep their
      // callbacks (and the buffers they captured) alive for the object's life.
      if (onProgress !== undefined) {
        try {
          request.off('dataReceive');
          request.off('headersReceive');
        } catch (offError) {
          // An abort already destroyed the request.
        }
      }
    }
  }

  /**
   * Keeps the platform's error code in the message.
   *
   * A `BusinessError` from the network stack carries a code that says whether
   * the address failed to resolve, the connection was refused, or the request
   * timed out. Replacing it with a single sentence removes the only information
   * the user or a log reader could act on.
   */
  private networkErrorMessage(error: Object, fallback: string): string {
    const code: number = (error as BusinessError).code;
    if (Number.isFinite(code) && code !== 0) {
      return `${fallback} (${code})`;
    }
    if (error instanceof Error && error.message.length > 0) {
      return `${fallback} (${error.message})`;
    }
    return fallback;
  }

  /**
   * Collects an image from a streaming response.
   *
   * The chunks are concatenated once at the end rather than grown per chunk,
   * which would copy the whole image on every packet. `Content-Length` is what
   * makes a percentage possible; the received count is still reported without
   * it, so the reader can show a moving bar.
   */
  private async fetchImageStream(
    request: http.HttpRequest,
    imageUrl: string,
    options: http.HttpRequestOptions,
    onProgress: ImageProgressCallback
  ): Promise<ArrayBuffer | undefined> {
    const chunks: Array<Uint8Array> = [];
    let received: number = 0;
    let total: number = 0;
    let responseCode: number = 0;
    let tooLarge: boolean = false;
    let wrongType: string = '';
    try {
      request.on('headersReceive', (header: Object) => {
        const headers: Record<string, string> = header as Record<string, string>;
        total = this.contentLengthOf(headers);
        // A 200 is not proof of an image: a captive portal, a proxy error page
        // or an HTML login form all arrive this way, and the stream path would
        // otherwise hand their bytes to the decoder and cache them as a page.
        //
        // Only an answer the server *labels* as a document is refused. Requiring
        // `image/` instead rejects good pages: LANraragi sends pages as
        // `application/x-download`, so that check made every page unreadable.
        const contentType: string = this.headerValue(headers, 'content-type').toLowerCase();
        if (this.isDocumentContentType(contentType)) {
          wrongType = contentType;
        }
        // Recorded here because only the headers carry the declared type and
        // length. The status is appended once the request settles: at this point
        // it is still unknown, and printing it as 0 would be a lie.
        AppLog.detail('http', `${imageUrl} type="${contentType}" length=${total}`);
      });
      request.on('dataReceive', (chunk: ArrayBuffer) => {
        if (chunk.byteLength <= 0 || tooLarge || wrongType.length > 0) {
          return;
        }
        received += chunk.byteLength;
        if (received > MAX_STREAMED_IMAGE_BYTES) {
          // Stop reading rather than accumulate any further; the stream is then
          // resolved as a failure and no image is assembled.
          tooLarge = true;
          chunks.length = 0;
          request.destroy();
          return;
        }
        chunks.push(new Uint8Array(chunk.slice(0)));
        onProgress(received, total);
      });
      responseCode = await request.requestInStream(imageUrl, options);
    } catch (error) {
      // A destroy on the size limit surfaces as a generic failure, so the flag
      // is what tells the two apart.
      if (tooLarge) {
        AppLog.warn('http', `${imageUrl} exceeded ${MAX_STREAMED_IMAGE_BYTES} bytes`);
        throw new Error(localized('图片超过大小上限'));
      }
      AppLog.error('http', `${imageUrl} failed: ${AppLog.describe(error)}`);
      throw new Error(this.networkErrorMessage(error, localized('图片加载失败')));
    }
    if (tooLarge) {
      throw new Error(localized('图片超过大小上限'));
    }
    if (wrongType.length > 0) {
      AppLog.error('http', `${imageUrl} answered with "${wrongType}", not an image`);
      throw new Error(`${localized('服务器返回的是网页或接口数据，不是图片')} (${wrongType})`);
    }
    AppLog.detail('http', `${imageUrl} -> HTTP ${responseCode}, ${received} bytes`);
    if (responseCode === 202) {
      return undefined;
    }
    if (responseCode < 200 || responseCode >= 300) {
      throw new Error(`${localized('图片请求返回 HTTP')} ${responseCode}`);
    }
    if (chunks.length === 0) {
      return undefined;
    }
    const image: Uint8Array = new Uint8Array(received);
    let offset: number = 0;
    chunks.forEach((chunk: Uint8Array) => {
      image.set(chunk, offset);
      offset += chunk.byteLength;
    });
    return image.buffer as ArrayBuffer;
  }

  /** Response headers, carrying credentials only for the server itself. */
  private imageHeaders(
    imageUrl: string,
    archiveId: string,
    pageNumber: number
  ): Record<string, string> {
    // A page URL comes from the server and may be absolute, so it can point
    // somewhere other than the configured server. Credentials and archive
    // headers must not follow it off-origin: the LAN API key grants full access
    // to the server, and plain-http responses can be tampered with on the wire.
    const sameOrigin: boolean = this.isSameOrigin(imageUrl);
    const headers: Record<string, string> = this.requestHeaders('image/*', sameOrigin);
    if (sameOrigin && archiveId.length > 0) {
      headers['X-Archive-Id'] = archiveId;
      headers['X-Page-Number'] = `${pageNumber}`;
    }
    return headers;
  }

  /**
   * `Content-Length` of a response header block, or 0 when it is absent.
   *
   * Header names are case-insensitive, and the platform does not promise a
   * particular casing, so the lookup ignores it: a miss here silently removes
   * the percentage from the reader's progress bar.
   */
  private contentLengthOf(header: Record<string, string>): number {
    const raw: string = this.headerValue(header, 'content-length');
    if (raw.length === 0) {
      return 0;
    }
    const parsed: number = Number.parseInt(raw, 10);
    return Number.isNaN(parsed) || parsed <= 0 ? 0 : parsed;
  }

  /** Value of a response header, matched without regard to name casing. */
  private headerValue(headers: Record<string, string>, wanted: string): string {
    for (const name of Object.keys(headers)) {
      if (name.toLowerCase() === wanted) {
        const value: string = headers[name];
        return value === undefined ? '' : value;
      }
    }
    return '';
  }

  /**
   * True only for content types that cannot be an image.
   *
   * Anything starting with `image/` is an image by definition — including
   * `image/svg+xml`, which a suffix rule for `+xml` would wrongly reject. A
   * missing or generic type is passed through so the decoder decides, which is
   * the only way pages keep working for a server that does not label images as
   * images: LANraragi sends them as `application/x-download`.
   */
  private isDocumentContentType(contentType: string): boolean {
    if (contentType.length === 0 || contentType.startsWith('image/')) {
      return false;
    }
    if (contentType.startsWith('text/')) {
      return true;
    }
    if (contentType.startsWith('application/json')) {
      return true;
    }
    // +xml documents, but not an image type that happens to end in +xml.
    return contentType.startsWith('application/') && contentType.endsWith('+xml');
  }

  private httpStatusError(label: string, responseCode: number): string {
    const status: string = `${responseCode}`;
    const refused: boolean = status === '401' || status === '403';
    return `${label}${localized('返回 HTTP', ' returned HTTP')} ${status}` +
      (refused ? localized('（API Key 不正确或无权限）', ' (wrong API key or no permission)') : '');
  }

  private async requestJsonOperation(
    method: http.RequestMethod,
    path: string,
    label: string,
    formBody: string = ''
  ): Promise<Record<string, Object>> {
    AppLog.info('http', `${method} ${path} (${label})`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const headers: Record<string, string> = this.requestHeaders('application/json');
      const options: http.HttpRequestOptions = {
        method: method,
        header: headers,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS
      };
      if (formBody.length > 0) {
        headers['Content-Type'] = 'application/x-www-form-urlencoded';
        options.extraData = formBody;
      }
      const response: http.HttpResponse = await request.request(this.baseUrl + path, options);
      let payload: Record<string, Object> = {};
      if (typeof response.result === 'string' && response.result.trim().length > 0) {
        try {
          payload = JSON.parse(response.result) as Record<string, Object>;
        } catch (parseError) {
          payload = {};
        }
      }
      if (response.responseCode < 200 || response.responseCode >= 300) {
        const serverError: Object | undefined = payload['error'];
        if (typeof serverError === 'string' && serverError.length > 0) {
          throw new Error(serverError);
        }
        throw new Error(this.httpStatusError(label, response.responseCode));
      }
      if (payload['success'] === 0) {
        const serverError: Object | undefined = payload['error'];
        if (typeof serverError === 'string' && serverError.length > 0) {
          throw new Error(serverError);
        }
        throw new Error(`${label}${localized('失败', ' failed')}`);
      }
      return payload;
    } catch (error) {
      AppLog.error('http', `${method} ${path} failed: ${AppLog.describe(error)}`);
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(`${label}${localized('失败', ' failed')}`);
    } finally {
      request.destroy();
    }
  }

  private async fetchJsonText(path: string, label: string): Promise<string> {
    AppLog.detail('http', `GET ${path} (${label})`);
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(this.baseUrl + path, {
        method: http.RequestMethod.GET,
        header: this.requestHeaders('application/json'),
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: ARCHIVE_INDEX_TIMEOUT_MS
      });
      if (response.responseCode < 200 || response.responseCode >= 300) {
        throw new Error(`${label}请求返回 HTTP ${response.responseCode}`);
      }
      if (typeof response.result !== 'string') {
        throw new Error(`${label}格式无法识别`);
      }
      AppLog.detail('http', `${label} ok: ${response.result.length} bytes`);
      return response.result;
    } catch (error) {
      AppLog.error('http', `${label} failed: ${AppLog.describe(error)}`);
      if (error instanceof Error && error.message.length > 0) {
        throw error;
      }
      throw new Error(`${label}加载失败`);
    } finally {
      request.destroy();
    }
  }

  /**
   * Turns a page path from the server into a request URL.
   *
   * A relative path is resolved against the configured server *including* its
   * base path, because LANraragi can be served under one (`LRR_BASE_URL`, a
   * reverse proxy). Resolving against the bare origin dropped that prefix, so
   * every page image 404ed while the rest of the API kept working.
   */
  private resolveArchivePageUrl(pagePath: string): string {
    if (this.isAbsoluteUrl(pagePath)) {
      if (!this.isSameOrigin(pagePath)) {
        throw new Error(localized('已拦截跨源页面地址', 'Blocked cross-origin page URL'));
      }
      return pagePath;
    }
    if (pagePath.startsWith('/')) {
      // Server-absolute: it already names its own path below the origin.
      return this.serverOrigin() + pagePath;
    }
    return `${this.baseUrl}/${pagePath}`;
  }

  /** True for a URL that carries its own scheme, whatever its case. */
  private isAbsoluteUrl(value: string): boolean {
    const schemeEnd: number = value.indexOf('://');
    if (schemeEnd <= 0) {
      return false;
    }
    const scheme: string = value.substring(0, schemeEnd).toLowerCase();
    return scheme === 'http' || scheme === 'https';
  }

  private authorizationHeader(): string {
    // A LANraragi server that has no API key configured is accessed without
    // credentials, and the Base64 helper rejects a zero-length Uint8Array, so an
    // empty key must not be encoded at all.
    if (this.apiKey.length === 0) {
      return '';
    }
    const encoder: util.TextEncoder = new util.TextEncoder();
    const base64: util.Base64Helper = new util.Base64Helper();
    const encodedKey: string = base64.encodeToStringSync(encoder.encodeInto(this.apiKey));
    return `Bearer ${encodedKey}`;
  }

  /**
   * Builds request headers.
   *
   * `withAuthorization` is false for requests that leave the configured server's
   * origin, so the API key is never sent to a host the server merely named.
   */
  private requestHeaders(accept: string, withAuthorization: boolean = true): Record<string, string> {
    const headers: Record<string, string> = {};
    if (accept.length > 0) {
      headers['Accept'] = accept;
    }
    if (withAuthorization) {
      const authorization: string = this.authorizationHeader();
      if (authorization.length > 0) {
        headers['Authorization'] = authorization;
      }
    }
    return headers;
  }

  /** The scheme://host[:port] part of the configured server URL. */
  private serverOrigin(): string {
    const origin: string = this.originOf(this.baseUrl);
    return origin.length === 0 ? this.baseUrl : origin;
  }

  /**
   * True when the URL points at the configured server itself.
   *
   * Credentials are attached from this answer, so it is compared field by field
   * rather than by string prefix: host names are case-insensitive, a default
   * port may or may not be written out, and `http://host/api.example.com` must
   * not read as the same server as `http://host`.
   */
  private isSameOrigin(url: string): boolean {
    const target: string = this.originOf(url);
    return target.length > 0 && target === this.serverOrigin().toLowerCase();
  }

  /**
   * Scheme, host and port of a URL, lower-cased, or '' when there is none.
   *
   * Kept to the parts that decide an origin: any path, query or fragment is
   * dropped so a URL below the configured base path still counts as the same
   * server.
   */
  private originOf(url: string): string {
    if (url.indexOf('\\') >= 0) {
      return '';
    }
    const match: RegExpMatchArray | null =
      url.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/(\[[^\]]+\]|[^/?#@\\]+)(?::(\d+))?(?:[/?#]|$)/);
    if (match === null) {
      return '';
    }
    const scheme: string = match[1].toLowerCase();
    const host: string = match[2].toLowerCase();
    const rawPort: string = match[3] ?? '';
    const isDefaultPort: boolean =
      (scheme === 'http' && rawPort === '80') ||
      (scheme === 'https' && rawPort === '443');
    const portSuffix: string = rawPort.length > 0 && !isDefaultPort ? `:${rawPort}` : '';
    return `${scheme}://${host}${portSuffix}`;
  }
}
