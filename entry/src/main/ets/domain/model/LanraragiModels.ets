import { localized } from '../../common/Localization';

export interface ServerInfoPayload {
  archives_per_page: number;
  debug_mode: boolean;
  has_password: boolean;
  motd: string;
  name: string;
  nofun_mode: boolean;
  server_tracks_progress: boolean;
  version: string;
  version_name: string;
}

export class ServerInfo {
  readonly archivesPerPage: number;
  readonly debugMode: boolean;
  readonly hasPassword: boolean;
  readonly motd: string;
  readonly name: string;
  readonly nofunMode: boolean;
  readonly serverTracksProgress: boolean;
  readonly version: string;
  readonly versionName: string;

  constructor(payload: ServerInfoPayload) {
    this.archivesPerPage = payload.archives_per_page;
    this.debugMode = payload.debug_mode;
    this.hasPassword = payload.has_password;
    this.motd = payload.motd;
    this.name = payload.name;
    this.nofunMode = payload.nofun_mode;
    this.serverTracksProgress = payload.server_tracks_progress;
    this.version = payload.version;
    this.versionName = payload.version_name;
  }

  static fromJson(json: string): ServerInfo {
    const payload: ServerInfoPayload = JSON.parse(json) as ServerInfoPayload;
    if (payload.name === undefined || payload.version === undefined ||
      payload.archives_per_page === undefined) {
      throw new Error(localized('服务器信息格式不完整', 'The server information is incomplete'));
    }
    return new ServerInfo(payload);
  }
}

export class ServerConfig {
  readonly serverUrl: string;
  readonly apiKey: string;

  constructor(serverUrl: string = '', apiKey: string = '') {
    this.serverUrl = serverUrl;
    this.apiKey = apiKey;
  }
}

/** A saved LANraragi endpoint and its locally protected API key. */
export class ServerProfile {
  readonly id: string;
  readonly name: string;
  readonly serverUrl: string;
  readonly apiKey: string;

  constructor(id: string, serverUrl: string, apiKey: string = '', name: string = '') {
    this.id = id;
    this.serverUrl = serverUrl;
    this.apiKey = apiKey;
    this.name = name.length > 0 ? name : serverUrl;
  }

  toConfig(): ServerConfig {
    return new ServerConfig(this.serverUrl, this.apiKey);
  }
}

export interface ArchiveTocPayload {
  page: number;
  name: string;
}

export class ArchiveTocEntry {
  readonly page: number;
  readonly name: string;

  constructor(page: number, name: string) {
    this.page = page;
    this.name = name;
  }

  static listFromPayloads(payloads?: Array<ArchiveTocPayload>): Array<ArchiveTocEntry> {
    if (payloads === undefined || payloads.length === 0) {
      return [];
    }
    const entries: Array<ArchiveTocEntry> = [];
    for (let index: number = 0; index < payloads.length; index += 1) {
      const item: ArchiveTocPayload = payloads[index];
      const page: number = typeof item.page === 'number' ?
        Math.floor(item.page) : Number.parseInt(`${item.page}`, 10);
      const name: string = typeof item.name === 'string' ? item.name.trim() : '';
      if (!Number.isNaN(page) && page > 0 && name.length > 0) {
        entries.push(new ArchiveTocEntry(page, name));
      }
    }
    entries.sort((left: ArchiveTocEntry, right: ArchiveTocEntry) => left.page - right.page);
    return entries;
  }

  toPayload(): ArchiveTocPayload {
    return {
      page: this.page,
      name: this.name
    };
  }
}

export class PageThumbnailJobResult {
  readonly jobId: number;
  readonly allReady: boolean;

  constructor(jobId: number = 0, allReady: boolean = false) {
    this.jobId = jobId;
    this.allReady = allReady;
  }
}

export class MinionJobStatus {
  readonly state: string;
  readonly task: string;
  readonly error: string;

  constructor(state: string = '', task: string = '', error: string = '') {
    this.state = state;
    this.task = task;
    this.error = error;
  }

  get isFinished(): boolean {
    return this.state === 'finished';
  }

  get isFailed(): boolean {
    return this.state === 'failed';
  }
}

export interface ArchiveIndexPayload {
  arcid: string;
  extension: string;
  isnew: string | boolean | number;
  tags?: string;
  summary?: string;
  title: string;
  pagecount: number;
  progress: number;
  lastreadtime?: number;
  archive_count?: number;
  toc?: Array<ArchiveTocPayload>;
}

@Observed
export class ArchiveItem {
  readonly id: string;
  readonly fileExtension: string;
  readonly isNew: boolean;
  readonly tags: string;
  readonly summary: string;
  readonly title: string;
  readonly pageCount: number;
  progress: number;
  // Epoch seconds of the last read, as reported by the server (the library index
  // already carries `lastreadtime`). Bumped locally while reading so the history
  // stays fresh until the next full index refresh.
  lastReadTime: number;
  readonly archiveCount: number;
  readonly dateAdded: number;
  readonly toc: Array<ArchiveTocEntry>;
  // `tags` never changes after construction, so the parsed forms are built once.
  // Sorting by a tag and rendering `displayTags` used to re-split the tag string
  // on every comparison and on every row render.
  private tagIndexCache: Map<string, string> | undefined = undefined;
  private tagItemsCache: Array<string> | undefined = undefined;
  private displayTagsCache: string | undefined = undefined;
  private searchKeyCache: string | undefined = undefined;

  constructor(payload: ArchiveIndexPayload) {
    this.id = payload.arcid;
    this.fileExtension = payload.extension;
    this.isNew = payload.isnew === true || payload.isnew === 1 ||
      payload.isnew === '1' || payload.isnew === 'true';
    this.tags = payload.tags ?? '';
    this.summary = payload.summary ?? '';
    this.title = payload.title;
    this.pageCount = payload.pagecount;
    this.progress = payload.progress;
    this.lastReadTime = payload.lastreadtime ?? 0;
    this.archiveCount = payload.archive_count ?? 0;
    this.toc = ArchiveTocEntry.listFromPayloads(payload.toc);
    this.dateAdded = this.extractNumericTag('date_added');
  }

  get progressText(): string {
    if (this.pageCount <= 0 || this.progress <= 0) {
      return localized('未读');
    }
    if (this.progress >= this.pageCount) {
      return localized('已读完');
    }
    return `${this.progress}/${this.pageCount}`;
  }

  get progressRatio(): number {
    if (this.pageCount <= 0 || this.progress <= 0) {
      return 0;
    }
    return Math.min(this.progress / this.pageCount, 1);
  }

  get readingState(): number {
    if (this.progress <= 0) {
      return 0;
    }
    if (this.pageCount > 0 && this.progress >= this.pageCount) {
      return 2;
    }
    return 1;
  }

  get displayAsNew(): boolean {
    return this.isNew && this.progress <= 0;
  }

  get displayTags(): string {
    if (this.displayTagsCache === undefined) {
      this.displayTagsCache = this.tagItems()
        .filter((tag: string) => !tag.toLowerCase().startsWith('date_added:'))
        .slice(0, 3)
        .join(' · ');
    }
    return this.displayTagsCache;
  }

  /** Parsed tags. The returned array is shared; callers must not mutate it. */
  tagItems(): Array<string> {
    if (this.tagItemsCache === undefined) {
      this.tagItemsCache = this.tags.length === 0 ? [] :
        this.tags.split(',')
          .map((tag: string) => tag.trim())
          .filter((tag: string) => tag.length > 0);
    }
    return this.tagItemsCache;
  }

  /** Namespace to value map, so a lookup never re-splits the tag string. */
  private tagIndex(): Map<string, string> {
    if (this.tagIndexCache === undefined) {
      const index: Map<string, string> = new Map<string, string>();
      const parts: Array<string> = this.tagItems();
      for (let position: number = 0; position < parts.length; position++) {
        const tag: string = parts[position];
        const separator: number = tag.indexOf(':');
        if (separator <= 0) {
          continue;
        }
        const namespace: string = tag.substring(0, separator).trim().toLowerCase();
        if (!index.has(namespace)) {
          index.set(namespace, tag.substring(separator + 1).trim());
        }
      }
      this.tagIndexCache = index;
    }
    return this.tagIndexCache;
  }

  tagValue(namespace: string): string {
    const value: string | undefined = this.tagIndex().get(namespace.toLowerCase());
    return value === undefined ? '' : value;
  }

  /** Lower-cased title and tags, built once for library search. */
  searchKey(): string {
    if (this.searchKeyCache === undefined) {
      this.searchKeyCache = `${this.title}\n${this.tags}`.toLowerCase();
    }
    return this.searchKeyCache;
  }

  private extractNumericTag(namespace: string): number {
    const value: string = this.tagValue(namespace);
    if (value.length === 0) {
      return 0;
    }
    const parsed: number = Number.parseInt(value);
    return Number.isNaN(parsed) ? 0 : parsed;
  }

  static listFromJson(json: string): Array<ArchiveItem> {
    const payloads: Array<ArchiveIndexPayload> =
      JSON.parse(json) as Array<ArchiveIndexPayload>;
    return ArchiveItem.listFromPayloads(payloads);
  }

  static listFromPayloads(payloads: Array<ArchiveIndexPayload>): Array<ArchiveItem> {
    return payloads.map((payload: ArchiveIndexPayload) => new ArchiveItem(payload));
  }

  toPayload(): ArchiveIndexPayload {
    return {
      arcid: this.id,
      extension: this.fileExtension,
      isnew: this.isNew,
      tags: this.tags,
      summary: this.summary,
      title: this.title,
      pagecount: this.pageCount,
      progress: this.progress,
      lastreadtime: this.lastReadTime,
      archive_count: this.archiveCount,
      toc: this.toc.map((entry: ArchiveTocEntry) => entry.toPayload())
    };
  }

  /** Records that the archive was just read, for the history ordering. */
  markReadAt(timestampSeconds: number): void {
    if (timestampSeconds > this.lastReadTime) {
      this.lastReadTime = timestampSeconds;
    }
  }

  withProgress(progress: number): ArchiveItem {
    const payload: ArchiveIndexPayload = this.toPayload();
    payload.progress = progress;
    return new ArchiveItem(payload);
  }

  setProgress(progress: number): void {
    this.progress = progress;
  }
}

export interface ArchiveSearchPayload {
  data: Array<ArchiveIndexPayload>;
  draw?: number;
  recordsFiltered: number;
  recordsTotal: number;
}

/**
 * A batch of library entries, plus the size of the whole result.
 *
 * `total` is what tells the caller whether another batch is worth asking for.
 * The server caps every page at its own `archives_per_page` setting and ignores
 * a larger request, so a batch arrives with whatever it decides to send.
 */
export class ArchiveIndexPageResult {
  readonly archives: Array<ArchiveItem>;
  readonly total: number;

  constructor(archives: Array<ArchiveItem>, total: number) {
    this.archives = archives;
    this.total = total;
  }
}

export interface CategoryPayload {
  archives?: Array<string>;
  id: string;
  last_used?: string;
  name: string;
  pinned: string | boolean | number;
  search?: string;
}

export class CategoryItem {
  readonly id: string;
  readonly name: string;
  readonly archiveIds: Array<string>;
  readonly search: string;
  readonly pinned: boolean;

  constructor(payload: CategoryPayload) {
    this.id = payload.id;
    this.name = payload.name;
    this.archiveIds = payload.archives ?? [];
    this.search = payload.search ?? '';
    this.pinned = payload.pinned === true || payload.pinned === 1 ||
      payload.pinned === '1' || payload.pinned === 'true';
  }

  get isStatic(): boolean {
    return this.search.trim().length === 0;
  }

  containsArchive(archiveId: string): boolean {
    return archiveId.length > 0 && this.archiveIds.indexOf(archiveId) >= 0;
  }

  static listFromJson(json: string): Array<CategoryItem> {
    const payloads: Array<CategoryPayload> =
      JSON.parse(json) as Array<CategoryPayload>;
    return CategoryItem.listFromPayloads(payloads);
  }

  static listFromPayloads(payloads: Array<CategoryPayload>): Array<CategoryItem> {
    return payloads.map((payload: CategoryPayload) => new CategoryItem(payload));
  }

  toPayload(): CategoryPayload {
    return {
      archives: this.archiveIds,
      id: this.id,
      name: this.name,
      pinned: this.pinned,
      search: this.search
    };
  }
}

export interface ArchivePagesPayload {
  pages: Array<string>;
  /**
   * Present when LANraragi has to extract the archive first: it answers with an
   * empty `pages` and a Minion job, and the caller is expected to come back.
   */
  job?: number;
}

/** Result of asking for an archive's page list. */
export class ArchivePagesResult {
  readonly pages: Array<ReaderPage>;
  /** Minion job extracting the archive, or 0 when there is none. */
  readonly jobId: number;

  constructor(pages: Array<ReaderPage>, jobId: number = 0) {
    this.pages = pages;
    this.jobId = jobId;
  }

  /** True when the server is still preparing this archive. */
  get isPreparing(): boolean {
    return this.pages.length === 0 && this.jobId > 0;
  }
}

export class ReaderPage {
  readonly path: string;
  readonly pageNumber: number;

  constructor(path: string, pageNumber: number) {
    this.path = path;
    // LANraragi progress and page APIs are one-based. ArkUI indices remain zero-based.
    this.pageNumber = pageNumber;
  }
}

export class ReaderRouteParams {
  readonly archive: ArchiveItem;
  readonly fromStart: boolean;
  readonly offline: boolean;
  readonly offlineServerUrl: string;

  constructor(
    archive: ArchiveItem,
    fromStart: boolean,
    offline: boolean = false,
    offlineServerUrl: string = ''
  ) {
    this.archive = archive;
    this.fromStart = fromStart;
    this.offline = offline;
    this.offlineServerUrl = offlineServerUrl;
  }
}

/** Parameters used when opening archive actions from an online or offline reader. */
export class ArchiveInfoRouteParams {
  readonly archive: ArchiveItem;
  readonly offline: boolean;
  readonly offlineServerUrl: string;

  constructor(
    archive: ArchiveItem,
    offline: boolean = false,
    offlineServerUrl: string = ''
  ) {
    this.archive = archive;
    this.offline = offline;
    this.offlineServerUrl = offlineServerUrl;
  }
}
