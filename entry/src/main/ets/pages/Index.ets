import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { ImageDiskCache } from '../data/cache/ImageDiskCache';
import { OfflineArchiveCache } from '../data/cache/OfflineArchiveCache';
import { DownloadManager } from '../data/download/DownloadManager';
import { OfflineProgressRepository } from '../data/download/OfflineProgressRepository';
import {
  CachedLibraryIndex,
  LibraryIndexCacheRepository
} from '../data/cache/LibraryIndexCacheRepository';
import {
  LibrarySettings,
  LibrarySettingsRepository
} from '../data/config/LibrarySettingsRepository';
import { ServerConfigRepository } from '../data/config/ServerConfigRepository';
import { LanraragiApiClient } from '../data/network/LanraragiApiClient';
import {
  ArchiveIndexPageResult,
  ArchiveInfoRouteParams,
  ArchiveItem,
  CategoryItem,
  isTankoubonId,
  ReaderRouteParams,
  ServerConfig,
  ServerInfo
} from '../domain/model/LanraragiModels';
import { ArchiveReaderPage } from '../features/reader/ArchiveReaderPage';
import { ArchiveInfoPage } from '../features/archive/ArchiveInfoPage';
import { CategoryManagePage } from '../features/category/CategoryManagePage';
import { TankoubonPickerSheet } from '../features/category/TankoubonPickerSheet';
import { SettingsPage } from '../features/settings/SettingsPage';
import { LogPage } from '../features/settings/LogPage';
import { DownloadedArchivesPage } from '../features/download/DownloadedArchivesPage';
import { DownloadManagerPage } from '../features/download/DownloadManagerPage';
import { HistoryPage } from '../features/history/HistoryPage';
import { LibraryProgressOverlayRepository } from '../data/cache/LibraryProgressOverlayRepository';
import { gridColumnsForWidth } from '../common/GridColumns';
import { archiveRowKey } from '../features/library/ArchiveRowKey';
import { ArchiveCoverView } from '../features/library/ArchiveCoverView';
import {
  ArchiveGridCard,
  ArchiveNewBadge,
  ArchiveProgressText,
  ArchiveSelectionCheckCircle
} from '../features/library/ArchiveGridCard';
import { RandomArchivesPage } from '../features/library/RandomArchivesPage';
import { AppLog } from '../data/log/AppLog';
import { describeUserFacingError, localized } from '../common/Localization';
import { EmptyStateView } from '../common/UiComponents';

/**
 * What to ask for when the server's page size is unknown.
 *
 * Larger than any sane `archives_per_page`, so the server clamps it to whatever
 * it is actually configured for. Used only until `/api/info` has been read.
 */
const PAGE_SIZE_PROBE: number = 1000;
const TANKOUBON_CATEGORY_ID: string = '__TANKOUBONS__';

/**
 * How long the loading indicator stays once a fetch has finished.
 *
 * The end of the list is reached before the last row is on screen, so a page
 * served from the server's cache can arrive before the user scrolls to where
 * the indicator would be — it would appear and vanish between frames. Holding
 * it for this long makes it visible on a fast page and simply part of the wait
 * on a slow one.
 */
const INDICATOR_LEAST_VISIBLE_MS: number = 500;

interface BatchDeleteDialogResult {
  index: number;
}

class ArchiveDataSource implements IDataSource {
  private items: Array<ArchiveItem> = [];
  private listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): ArchiveItem {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }

  replace(items: Array<ArchiveItem>): void {
    this.items = items;
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataReloaded();
    });
  }

  /**
   * Adds a page without rebuilding the list.
   *
   * Lazy loading appends one page at a time; reloading per page would discard
   * and recreate every visible row, and the list would jump back to the top
   * while the user is reading it.
   */
  append(more: Array<ArchiveItem>): void {
    if (more.length === 0) {
      return;
    }
    const existingIds: Set<string> = new Set<string>();
    for (let index: number = 0; index < this.items.length; index += 1) {
      existingIds.add(this.items[index].id);
    }
    const first: number = this.items.length;
    let addedCount: number = 0;
    for (let index: number = 0; index < more.length; index += 1) {
      const item: ArchiveItem = more[index];
      if (!existingIds.has(item.id)) {
        existingIds.add(item.id);
        this.items.push(item);
        addedCount += 1;
      }
    }
    if (addedCount === 0) {
      return;
    }
    this.listeners.forEach((listener: DataChangeListener) => {
      for (let offset: number = 0; offset < addedCount; offset += 1) {
        listener.onDataAdd(first + offset);
      }
    });
  }

  /**
   * Swaps in a new instance carrying the page position.
   *
   * Writing to the existing instance was not enough: the grid keeps whatever
   * `getData` returned when it built the row, and that reference never saw the
   * write — the card kept its old text and a tap on it handed the reader the old
   * position. A new instance plus `onDataChange` is what rebuilds the row and
   * carries the new position into the tap.
   */
  updateProgress(archiveId: string, pageNumber: number): ArchiveItem | undefined {
    const index: number = this.items.findIndex((archive: ArchiveItem) => {
      return archive.id === archiveId;
    });
    if (index < 0) {
      return undefined;
    }
    const updated: ArchiveItem = this.items[index].withProgress(pageNumber);
    this.items[index] = updated;
    this.listeners.forEach((listener: DataChangeListener) => {
      listener.onDataChange(index);
    });
    return updated;
  }

  visibleIds(): Array<string> {
    return this.items.map((archive: ArchiveItem) => archive.id);
  }
}

@Entry
@Component
struct Index {
  @Provide('pathStack') private pathStack: NavPathStack = new NavPathStack();
  @State private serverUrl: string = '';
  @State private apiKey: string = '';
  @State private isLoading: boolean = false;
  @State private errorMessage: string = '';
  @State private isLibraryLoading: boolean = false;
  // A startup refresh runs without hiding the cached library, so it needs its
  // own flag: the page keeps showing content while this is true.
  @State private isLibraryRefreshing: boolean = false;
  @State private libraryError: string = '';
  // Non-blocking hint shown above the grid, e.g. when a background refresh
  // failed and the library on screen is the cached one.
  @State private libraryNotice: string = '';
  @State private searchText: string = '';
  @State private isSearchMode: boolean = false;
  @State private isSelectionMode: boolean = false;
  @State private selectedArchiveIds: Array<string> = [];
  @State private isBatchDeleting: boolean = false;
  @State private batchDeleteDone: number = 0;
  @State private batchDeleteTotal: number = 0;
  @State private isTankoubonPickerVisible: boolean = false;
  @State private isCategoryPopupVisible: boolean = false;
  @State private isSortPopupVisible: boolean = false;
  @State private visibleArchiveCount: number = 0;
  /**
   * Set while the app is not the foreground window.
   *
   * The task switcher shows a snapshot of the app, and this app's snapshots are
   * covers and page images, so the whole page is blurred as soon as the window
   * loses the foreground. Written by `EntryAbility`.
   */
  @StorageProp('lanarkPrivacyCover') private privacyCover: boolean = false;
  @State private categories: Array<CategoryItem> = [];
  @State private bookmarkCategoryId: string = '';
  @StorageProp('lanarkCategoriesChangedToken') @Watch('onGlobalCategoriesChanged')
  private categoriesChangedToken: string = '';
  @StorageProp('lanarkTankoubonsChangedToken') @Watch('onGlobalTankoubonsChanged')
  private tankoubonsChangedToken: string = '';
  @State private selectedCategoryId: string = '';
  @State private selectedCategoryName: string = '全部';
  @State private sortModeIndex: number = 0;
  @State private sortAscending: boolean = false;
  @State private hideCompleted: boolean = false;
  @State private gridLayout: boolean = true;
  @State private gridColumns: number = 0;
  // Whether covers fill their card or are shown whole (library setting).
  @State private coverCrop: boolean = true;
  @State private libraryContentWidth: number = 0;
  private allArchives: Array<ArchiveItem> = [];
  private completeArchiveIndex: Array<ArchiveItem> = [];
  private archiveDataSource: ArchiveDataSource = new ArchiveDataSource();
  private progressPersistTimer: number = -1;
  private searchDebounceTimer: number = -1;
  // Progress changed since the index was last written in full. Kept small on
  // purpose: rewriting the whole index per page turn serialised every archive
  // (tags included) and wrote it synchronously on the UI thread.
  private pendingProgress: Record<string, number> = {};
  // Read times bumped locally since the index was last written in full, kept in
  // the same overlay as `pendingProgress` so the history order survives a
  // restart before the next refresh reports the server's own `lastreadtime`.
  private pendingReadTimes: Record<string, number> = {};
  // Lazy loading: the client holds only the pages fetched so far, and asks for
  // the next one when the user reaches the end. Ordering, filtering and search
  // are server-side, so a partial list is still a correct answer.
  /**
   * Identifies the current listing request.
   *
   * Bumped whenever the query changes so a page that arrives late can tell it
   * belongs to a listing the user has already replaced, and is dropped instead
   * of being appended to the new one.
   */
  private libraryRequestId: number = 0;
  private loadedCount: number = 0;
  // Shown in the header, so it has to be observable: the server reports this
  // total with every page, and it is what the header describes.
  @State private totalCount: number = 0;
  // Preserves the server-reported total for the unfiltered "全部" listing so
  // switching to a category and back restores lazy-loading pagination.
  private fullLibraryTotalCount: number = 0;
  private isLoadingMore: boolean = false;
  // Kept apart from `isLoadingMore`: the fetch may be running while the
  // indicator is deliberately still hidden.
  @State private showLoadingIndicator: boolean = false;
  @State private isHeaderHidden: boolean = false;
  private gridScroller: Scroller = new Scroller();
  private listScroller: Scroller = new Scroller();
  private scrollDeltaAccumulator: number = 0;
  private indicatorDelayTimer: number = -1;
  // The server pages by its own `archives_per_page`, so the client asks for that
  // many instead of trying to override it.
  private serverPageSize: number = 0;
  private pendingSortRefresh: number = -1;
  // O(1) progress lookup instead of scanning the library on every page turn.
  private archiveById: Map<string, ArchiveItem> = new Map<string, ArchiveItem>();
  private libraryLandscape: boolean = false;
  private readerFullscreenActive: boolean = false;
  private libraryWindowRequestId: number = 0;

  aboutToAppear(): void {
    this.beginReaderCacheSession();
    this.restoreLibrarySettings();
    this.restoreConfig();
    this.refreshLibraryWindowSize();
  }

  /**
   * Starts this process' reading session and sweeps left-over reader pages.
   *
   * The reader drops the pages of a document when it is closed, so a stale
   * folder only survives a process that was killed while reading, or a build
   * that did not clean up at all. Nothing can be reading this early, and the
   * session identifier makes this run write into a folder of its own, so the
   * sweep can never delete pages of a document opened afterwards.
   */
  private beginReaderCacheSession(): void {
    AppLog.info('index', 'library page appeared');
    try {
      AppStorage.setOrCreate(
        'lanarkReaderCacheSession',
        ImageDiskCache.newSessionToken()
      );
    } catch (error) {
      // Without an identifier a reader falls back to the shared folder; the
      // mtime guard in the cache still keeps a cleanup away from new pages.
    }
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      new ImageDiskCache(context, this.serverUrl).clearReaderRootAsync().catch(() => {});
    } catch (error) {
      // Stale pages only cost disk space; reading must not wait for them.
    }
  }

  onBackPress(): boolean {
    if (this.isTankoubonPickerVisible) {
      this.isTankoubonPickerVisible = false;
      return true;
    }
    if (this.isSelectionMode) {
      if (!this.isBatchDeleting) {
        this.exitSelectionMode();
      }
      return true;
    }
    if (this.isSearchMode) {
      this.exitSearchMode();
      return true;
    }
    return false;
  }

  build() {
    Navigation(this.pathStack) {
      Stack() {
        this.connectedPage()
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.page_background'))
    }
    .mode(NavigationMode.Stack)
    .title('LanArk')
    .titleMode(NavigationTitleMode.Mini)
    .hideTitleBar(true)
    .hideBackButton(true)
    .navDestination(this.pageRouter)
    .width('100%')
    .height('100%')
    // A plain blur rather than a material: the window is covered within a few
    // milliseconds of leaving the foreground, and this is the cheaper pass to
    // get onto the screen before the task switcher takes its snapshot. The radius
    // is large enough that a cover reads as a soft patch of colour with no
    // recognisable shapes.
    .blur(this.privacyCover ? 80 : 0)
    .onAreaChange((oldValue: Area, newValue: Area) => {
      if (typeof newValue.width === 'number' && newValue.width > 0 &&
        typeof newValue.height === 'number' && newValue.height > 0) {
        this.libraryLandscape = newValue.width > newValue.height;
        this.applyLibraryWindowBars();
      }
    })
    .backgroundColor($r('app.color.page_background'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }

  @Builder
  private pageRouter(name: string, param: Object) {
    if (name === 'ArchiveReader') {
      ArchiveReaderPage({
        params: param as ReaderRouteParams,
        onProgressChanged: (archiveId: string, pageNumber: number): void => {
          this.updateArchiveProgress(archiveId, pageNumber);
        },
        onReaderFullscreenChanged: (active: boolean): void => {
          this.readerFullscreenActive = active;
          if (!active) {
            this.applyLibraryWindowBars();
          }
        }
      })
    } else if (name === 'ArchiveInfo') {
      ArchiveInfoPage({
        archive: this.archiveInfoParams(param).archive,
        offline: this.archiveInfoParams(param).offline,
        offlineServerUrl: this.archiveInfoParams(param).offlineServerUrl,
        onOpenChapter: this.archiveInfoParams(param).onOpenChapter,
        onTagSelected: (tag: string): void => {
          this.openSearchForTag(tag);
        },
        onArchiveDeleted: (archiveId: string): void => {
          this.removeDeletedArchive(archiveId);
        },
        onLocalDownloadDeleted: (archiveId: string): void => {
          this.pathStack.clear();
          this.pathStack.pushPath({
            name: 'DownloadedArchives',
            param: new Object()
          });
        }
      })
    } else if (name === 'Settings') {
      SettingsPage({
        onServerSaved: (config: ServerConfig): void => {
          this.applyServerConfig(config);
        },
        onServerCleared: (): void => {
          this.applyClearedServerConfig();
        },
        onLibrarySettingsSaved: (settings: LibrarySettings): void => {
          this.applyLibrarySettings(settings);
        }
      })
    } else if (name === 'DownloadedArchives') {
      DownloadedArchivesPage()
    } else if (name === 'CategoryManage') {
      CategoryManagePage()
    } else if (name === 'RandomArchives') {
      RandomArchivesPage()
    } else if (name === 'DownloadManager') {
      DownloadManagerPage()
    } else if (name === 'DiagnosticLog') {
      LogPage()
    } else if (name === 'History') {
      HistoryPage({
        // A provider rather than a snapshot: the page re-reads the list every
        // time it is shown, so it never renders archives removed meanwhile.
        archivesProvider: (): Array<ArchiveItem> => {
          return this.completeArchiveIndex;
        }
      })
    } else {
      // An unregistered route name would otherwise render an empty destination
      // with no indication of what went wrong.
      Column() {
        Text(localized('无法打开该页面'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(15)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.page_background'))
    }
  }

  private archiveInfoParams(param: Object): ArchiveInfoRouteParams {
    return param instanceof ArchiveInfoRouteParams ?
      param : new ArchiveInfoRouteParams(param as ArchiveItem);
  }

  @Builder
  private connectedPage() {
    Stack({ alignContent: Alignment.Bottom }) {
      // Main viewport: full-height scrollable content layered beneath a floating
      // fade-out top header and top-edge gradient scrim.
      Stack({ alignContent: Alignment.Top }) {
        Column() {
          if (this.isLibraryLoading) {
            Column({ space: 14 }) {
              LoadingProgress()
                .width(36)
                .height(36)
                .color($r('app.color.accent'))
              Text($r('app.string.loading_library'))
                .copyOption(CopyOptions.LocalDevice)
                .fontSize(14)
                .fontColor($r('app.color.text_secondary'))
            }
            .justifyContent(FlexAlign.Center)
            .width('100%')
            .layoutWeight(1)
            .padding({ top: this.libraryHeaderTopInset(), bottom: 72 })
          } else if (this.serverUrl.length === 0) {
            EmptyStateView({
              icon: $r('app.media.icon_server'),
              title: localized('欢迎使用 LanArk'),
              description: localized('请先在设置中配置服务器，然后点击刷新获取档案索引'),
              actionLabel: localized('前往配置服务器'),
              onAction: (): void => {
                this.pathStack.pushPath({ name: 'Settings', param: new Object() });
              }
            })
              .padding({ top: this.libraryHeaderTopInset() })
          } else if (this.libraryError.length > 0) {
            EmptyStateView({
              icon: $r('app.media.icon_info'),
              title: localized('档案索引加载失败'),
              description: this.libraryError,
              isError: true,
              actionLabel: localized('重试'),
              onAction: (): void => {
                this.reloadLibrary();
              },
              secondaryActionLabel: localized('设置'),
              onSecondaryAction: (): void => {
                this.pathStack.pushPath({ name: 'Settings', param: new Object() });
              }
            })
              .padding({ top: this.libraryHeaderTopInset() })
          } else if (this.visibleArchiveCount === 0) {
            EmptyStateView({
              icon: this.isSearchMode ? $r('app.media.icon_search') : $r('app.media.icon_category'),
              title: localized('没有找到档案', 'No archives found'),
              description: this.isSearchMode ?
                localized('换一个标题或标签关键词试试', 'Try another title or tag keyword') :
                localized('尝试切换分类或点击右上角刷新档案库', 'Try another category or tap Refresh to update the library'),
              actionLabel: this.isSearchMode ? localized('退出搜索') : localized('刷新档案库'),
              onAction: (): void => {
                if (this.isSearchMode) {
                  this.exitSearchMode();
                } else {
                  this.reloadLibrary();
                }
              }
            })
              .padding({ top: this.libraryHeaderTopInset() })
          } else {
            if (this.gridLayout) {
              Stack({ alignContent: Alignment.Bottom }) {
                Grid(this.gridScroller) {
                  LazyForEach(this.archiveDataSource, (archive: ArchiveItem) => {
                    GridItem() {
                      ArchiveGridCard({
                        archive: archive,
                        coverCrop: this.coverCrop,
                        serverUrl: this.serverUrl,
                        apiKey: this.apiKey,
                        selectable: true
                      })
                    }
                    .onClick(() => {
                      if (this.isSelectionMode) {
                        this.toggleArchiveSelection(archive.id);
                      } else {
                        this.openArchiveReader(archive);
                      }
                    })
                    .gesture(
                      LongPressGesture({ repeat: false, duration: 400 })
                        .onAction(() => {
                          if (!this.isBatchDeleting) {
                            this.enterSelectionModeWith(archive.id);
                          }
                        })
                    )
                  }, (archive: ArchiveItem) => archiveRowKey(archive, 'grid'))
                }
                .columnsTemplate(this.gridColumnsTemplate())
                .columnsGap(12)
                .rowsGap(12)
                .padding({
                  top: this.libraryHeaderTopInset(),
                  bottom: this.isSelectionMode ? 104 : (this.isSearchMode ? 24 : 104)
                })
                .width('100%')
                .layoutWeight(1)
                .cachedCount(6)
                .edgeEffect(EdgeEffect.Spring)
                .scrollBar(BarState.Off)
                .onDidScroll((scrollOffset: number, scrollState: ScrollState) => {
                  this.handleLibraryScroll(scrollOffset, this.gridScroller);
                })
                .onReachEnd(() => {
                  this.loadNextPage();
                })
                .onAreaChange((oldValue: Area, newValue: Area) => {
                  if (typeof newValue.width === 'number' && newValue.width > 0) {
                    this.updateLibraryContentWidthVp(newValue.width);
                  }
                })

                if (this.showLoadingIndicator) {
                  this.loadingMoreIndicator()
                }
              }
              .width('100%')
              .layoutWeight(1)
            } else {
              Stack({ alignContent: Alignment.Bottom }) {
                List({ space: 12, scroller: this.listScroller }) {
                  LazyForEach(this.archiveDataSource, (archive: ArchiveItem) => {
                    ListItem() {
                      this.archiveRow(archive)
                    }
                    .onClick(() => {
                      if (this.isSelectionMode) {
                        this.toggleArchiveSelection(archive.id);
                      } else {
                        this.openArchiveReader(archive);
                      }
                    })
                    .gesture(
                      LongPressGesture({ repeat: false, duration: 400 })
                        .onAction(() => {
                          if (!this.isBatchDeleting) {
                            this.enterSelectionModeWith(archive.id);
                          }
                        })
                    )
                  }, (archive: ArchiveItem) => archiveRowKey(archive))
                }
                .padding({
                  top: this.libraryHeaderTopInset(),
                  bottom: this.isSelectionMode ? 104 : (this.isSearchMode ? 24 : 104)
                })
                .width('100%')
                .layoutWeight(1)
                .cachedCount(8)
                .edgeEffect(EdgeEffect.Spring)
                .scrollBar(BarState.Off)
                .onDidScroll((scrollOffset: number, scrollState: ScrollState) => {
                  this.handleLibraryScroll(scrollOffset, this.listScroller);
                })
                .onReachEnd(() => {
                  this.loadNextPage();
                })

                if (this.showLoadingIndicator) {
                  this.loadingMoreIndicator()
                }
              }
              .width('100%')
              .layoutWeight(1)
            }
          }
        }
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: 1400 })
        .padding({ left: 16, right: 16 })

        // Smooth top-edge fade gradient: dissolves scrolling covers cleanly into
        // the background instead of a hard clip edge, and deepens when the
        // floating header is visible.
        Row()
          .width('100%')
          .height(this.isHeaderHidden && !this.isSearchMode && !this.isSelectionMode ?
            64 : this.libraryHeaderTopInset() + 22)
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: this.isHeaderHidden && !this.isSearchMode && !this.isSelectionMode ? [
              [$r('app.color.page_background'), 0.0],
              [$r('app.color.page_bg_fade_strong'), 0.35],
              [$r('app.color.page_bg_fade_mid'), 0.68],
              [$r('app.color.page_bg_fade_zero'), 1.0]
            ] : [
              [$r('app.color.page_background'), 0.0],
              [$r('app.color.page_background'), 0.56],
              [$r('app.color.page_bg_fade_strong'), 0.78],
              [$r('app.color.page_bg_fade_zero'), 1.0]
            ]
          })
          .animation({ duration: 240, curve: Curve.EaseOut })
          .hitTestBehavior(HitTestMode.None)

        // Floating top bar that smoothly fades out on upward scroll and fades
        // back in as soon as the user scrolls down or reaches the top.
        Column({ space: 10 }) {
          if (this.isSelectionMode) {
            Row({ space: 10 }) {
              Button({ type: ButtonType.Circle }) {
                Text('×')
                  .fontSize(20)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.text_primary'))
              }
              .width(40)
              .height(40)
              .backgroundColor($r('app.color.surface'))
              .border({ width: 0.5, color: $r('app.color.card_border') })
              .shadow({ radius: 10, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
              .enabled(!this.isBatchDeleting)
              .accessibilityText(localized('退出多选'))
              .onClick(() => {
                this.exitSelectionMode();
              })

              Text(localized(`已选 ${this.selectedArchiveIds.length} 项`,
                `${this.selectedArchiveIds.length} selected`))
                .fontSize(19)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)

              Button(this.isAllVisibleSelected() ?
                localized('取消全选') : localized('全选'))
                .height(36)
                .padding({ left: 14, right: 14 })
                .borderRadius(18)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.accent_text'))
                .backgroundColor($r('app.color.accent_soft'))
                .enabled(!this.isBatchDeleting && this.visibleArchiveCount > 0)
                .onClick(() => {
                  this.toggleSelectAllVisible();
                })
            }
            .width('100%')
            .padding({ top: 4 })
          } else if (this.isSearchMode) {
            Row({ space: 10 }) {
              Button({ type: ButtonType.Circle }) {
                Image($r('app.media.icon_chevron_left'))
                  .width(20)
                  .height(20)
                  .renderMode(ImageRenderMode.Template)
                  .fillColor($r('app.color.text_primary'))
              }
              .width(40)
              .height(40)
              .backgroundColor($r('app.color.surface'))
              .border({ width: 0.5, color: $r('app.color.card_border') })
              .shadow({ radius: 10, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
              .accessibilityText(localized('退出搜索'))
              .onClick(() => {
                this.exitSearchMode();
              })

              Row({ space: 8 }) {
                Image($r('app.media.icon_search'))
                  .width(18)
                  .height(18)
                  .renderMode(ImageRenderMode.Template)
                  .fillColor($r('app.color.accent'))

                TextInput({
                  placeholder: $r('app.string.search_placeholder'),
                  text: this.searchText
                })
                  .defaultFocus(true)
                  .type(InputType.Normal)
                  .enterKeyType(EnterKeyType.Search)
                  .fontSize(15)
                  .fontColor($r('app.color.text_primary'))
                  .placeholderColor($r('app.color.text_tertiary'))
                  .backgroundColor(Color.Transparent)
                  .layoutWeight(1)
                  .onChange((value: string) => {
                    this.searchText = value;
                    this.scheduleArchiveFilter();
                  })

                if (this.searchText.length > 0) {
                  Button({ type: ButtonType.Circle }) {
                    Text('×')
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_secondary'))
                  }
                  .width(26)
                  .height(26)
                  .backgroundColor($r('app.color.surface_muted'))
                  .accessibilityText(localized('清除'))
                  .onClick(() => {
                    this.searchText = '';
                    this.scheduleArchiveFilter();
                  })
                }
              }
              .height(42)
              .padding({ left: 14, right: 10 })
              .layoutWeight(1)
              .backgroundColor($r('app.color.surface'))
              .border({ width: 0.5, color: $r('app.color.card_border') })
              .shadow({ radius: 12, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
              .borderRadius(21)
            }
            .width('100%')
            .padding({ top: 4 })
          } else {
            Column({ space: 10 }) {
              // Primary HarmonyOS NEXT header: spacious brand/title + 3 clean icon actions.
              Row({ space: 10 }) {
                Row({ space: 8 }) {
                  Text(this.selectedCategoryId.length === 0 ?
                    'LanArk' : this.selectedCategoryName)
                    .copyOption(CopyOptions.LocalDevice)
                    .fontSize(24)
                    .fontWeight(FontWeight.Bold)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: '68%' })

                  if (this.totalCount > 0) {
                    Text(`${this.totalCount}`)
                      .fontSize(12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.accent_text'))
                      .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                      .backgroundColor($r('app.color.accent_soft'))
                      .borderRadius(99)
                  }

                  if (this.isLibraryRefreshing) {
                    LoadingProgress()
                      .width(18)
                      .height(18)
                      .color($r('app.color.accent'))
                      .accessibilityText(localized('正在刷新档案库'))
                  }
                }
                .layoutWeight(1)
                .alignItems(VerticalAlign.Center)

                Button({ type: ButtonType.Circle }) {
                  Image($r('app.media.icon_search'))
                    .width(19)
                    .height(19)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor($r('app.color.text_primary'))
                }
                .width(38)
                .height(38)
                .backgroundColor($r('app.color.surface'))
                .border({ width: 0.5, color: $r('app.color.card_border') })
                .shadow({ radius: 10, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
                .accessibilityText(localized('搜索档案'))
                .onClick(() => {
                  this.enterSearchMode();
                })

                Button({ type: ButtonType.Circle }) {
                  Image($r('app.media.icon_refresh'))
                    .width(18)
                    .height(18)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor(this.isLibraryLoading || this.isLibraryRefreshing ?
                      $r('app.color.text_tertiary') : $r('app.color.text_primary'))
                }
                .width(38)
                .height(38)
                .enabled(!this.isLibraryLoading && !this.isLibraryRefreshing)
                .backgroundColor($r('app.color.surface'))
                .border({ width: 0.5, color: $r('app.color.card_border') })
                .shadow({ radius: 10, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
                .accessibilityText(localized('刷新档案库'))
                .onClick(() => {
                  this.reloadLibrary();
                })

                Button({ type: ButtonType.Circle }) {
                  Image($r('app.media.icon_settings'))
                    .width(19)
                    .height(19)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor($r('app.color.text_primary'))
                }
                .width(38)
                .height(38)
                .backgroundColor($r('app.color.surface'))
                .border({ width: 0.5, color: $r('app.color.card_border') })
                .shadow({ radius: 10, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
                .accessibilityText(localized('应用设置'))
                .onClick(() => {
                  this.pathStack.pushPath({
                    name: 'Settings',
                    param: new Object()
                  });
                })
              }
              .width('100%')
              .padding({ top: 4 })

              // Secondary compact filter & view-mode capsule bar.
              Row({ space: 8 }) {
                Row({ space: 6 }) {
                  Image($r('app.media.icon_category'))
                    .width(15)
                    .height(15)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor(this.selectedCategoryId.length > 0 ?
                      $r('app.color.accent_text') : $r('app.color.text_secondary'))
                  Text(this.selectedCategoryId.length === 0 ?
                    localized('全部') : this.selectedCategoryName)
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.selectedCategoryId.length > 0 ?
                      $r('app.color.accent_text') : $r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .constraintSize({ maxWidth: 112 })
                }
                .height(34)
                .padding({ left: 12, right: 12 })
                .borderRadius(17)
                .backgroundColor(this.selectedCategoryId.length > 0 ?
                  $r('app.color.accent_soft') : $r('app.color.surface'))
                .border({ width: 0.5, color: $r('app.color.card_border') })
                .shadow({ radius: 8, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
                .accessibilityText(`${localized('选择分类')}，${localized('当前为', 'current')}: ${this.selectedCategoryName}`)
                .onClick(() => {
                  this.isSortPopupVisible = false;
                  this.isCategoryPopupVisible = !this.isCategoryPopupVisible;
                })
                .bindPopup(this.isCategoryPopupVisible, {
                  builder: this.categoryPopup,
                  placement: Placement.BottomLeft,
                  popupColor: $r('app.color.surface'),
                  enableArrow: true,
                  autoCancel: true,
                  onStateChange: (event: PopupStateChangeParam) => {
                    this.isCategoryPopupVisible = event.isVisible;
                  }
                })

                Row({ space: 5 }) {
                  Image($r('app.media.icon_sort'))
                    .width(15)
                    .height(15)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor($r('app.color.text_secondary'))
                  Text(`${this.sortModeLabel()} ${this.sortAscending ? '↑' : '↓'}`)
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                }
                .height(34)
                .padding({ left: 12, right: 12 })
                .borderRadius(17)
                .backgroundColor($r('app.color.surface'))
                .border({ width: 0.5, color: $r('app.color.card_border') })
                .shadow({ radius: 8, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 })
                .accessibilityText(`${localized('排序')}，${localized('当前为', 'current')}: ${this.sortModeLabel()}, ${localized(this.sortAscending ? '升序' : '降序')}`)
                .onClick(() => {
                  this.isCategoryPopupVisible = false;
                  this.isSortPopupVisible = !this.isSortPopupVisible;
                })
                .bindPopup(this.isSortPopupVisible, {
                  builder: this.sortPopup,
                  placement: Placement.BottomLeft,
                  popupColor: $r('app.color.surface'),
                  enableArrow: true,
                  autoCancel: true,
                  onStateChange: (event: PopupStateChangeParam) => {
                    this.isSortPopupVisible = event.isVisible;
                  }
                })

                Blank()

                if (this.visibleArchiveCount > 0 && this.serverUrl.length > 0) {
                  Row({ space: 4 }) {
                    Text(localized('多选'))
                      .fontSize(12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_secondary'))
                  }
                  .height(34)
                  .padding({ left: 11, right: 11 })
                  .borderRadius(17)
                  .backgroundColor($r('app.color.surface_muted'))
                  .accessibilityText(localized('多选'))
                  .onClick(() => {
                    this.enterSelectionMode();
                  })
                }

                Row({ space: 4 }) {
                  Text(this.gridLayout ? localized('网格') : localized('列表'))
                    .fontSize(12)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.text_secondary'))
                }
                .height(34)
                .padding({ left: 12, right: 12 })
                .borderRadius(17)
                .backgroundColor($r('app.color.surface_muted'))
                .accessibilityText(localized('切换网格或列表视图'))
                .onClick(() => {
                  this.gridLayout = !this.gridLayout;
                  this.isHeaderHidden = false;
                  this.saveLibrarySettings();
                })
              }
              .width('100%')
            }
            .width('100%')
          }

          if (this.libraryNotice.length > 0) {
            Row({ space: 8 }) {
              Image($r('app.media.icon_info'))
                .width(15)
                .height(15)
                .renderMode(ImageRenderMode.Template)
                .fillColor($r('app.color.accent_text'))
              Text(this.libraryNotice)
                .copyOption(CopyOptions.LocalDevice)
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            .backgroundColor($r('app.color.accent_soft'))
            .borderRadius(12)
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: 1400 })
        .padding({ left: 16, right: 16, top: 6 })
        .opacity(this.isHeaderHidden && !this.isSearchMode && !this.isSelectionMode ? 0 : 1)
        .translate({ y: this.isHeaderHidden && !this.isSearchMode && !this.isSelectionMode ? -28 : 0 })
        .animation({ duration: 240, curve: Curve.EaseOut })
        .hitTestBehavior(this.isHeaderHidden && !this.isSearchMode && !this.isSelectionMode ?
          HitTestMode.None : HitTestMode.Default)
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.page_background'))

      // Soft bottom-edge fade scrim behind the floating dock for symmetrical polish.
      if (this.isSelectionMode) {
        Row()
          .width('100%')
          .height(92)
          .linearGradient({
            direction: GradientDirection.Top,
            colors: [
              [$r('app.color.page_background'), 0.0],
              [$r('app.color.page_bg_fade_strong'), 0.35],
              [$r('app.color.page_bg_fade_zero'), 1.0]
            ]
          })
          .hitTestBehavior(HitTestMode.None)

        this.selectionActionDock()
      } else if (!this.isSearchMode) {
        Row()
          .width('100%')
          .height(92)
          .linearGradient({
            direction: GradientDirection.Top,
            colors: [
              [$r('app.color.page_background'), 0.0],
              [$r('app.color.page_bg_fade_strong'), 0.35],
              [$r('app.color.page_bg_fade_zero'), 1.0]
            ]
          })
          .hitTestBehavior(HitTestMode.None)

        this.floatingBottomDock()
      }

      if (this.isTankoubonPickerVisible && this.serverUrl.length > 0) {
        TankoubonPickerSheet({
          archiveIds: this.selectedNormalArchiveIds(),
          headerSubtitle: localized(`已选 ${this.selectedNormalArchiveIds().length} 个档案`,
            `${this.selectedNormalArchiveIds().length} archive(s) selected`),
          serverUrl: this.serverUrl,
          apiKey: this.apiKey,
          darkSurface: false,
          onChanged: (): void => {
            this.exitSelectionMode();
            AppStorage.setOrCreate('lanarkTankoubonsChangedToken', `${Date.now()}`);
          },
          onClose: (): void => {
            this.isTankoubonPickerVisible = false;
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
  }

  private libraryHeaderTopInset(): number {
    const noticeExtra: number = this.libraryNotice.length > 0 ? 44 : 0;
    return (this.isSelectionMode || this.isSearchMode ? 64 : 104) + noticeExtra;
  }

  private handleLibraryScroll(scrollOffset: number, scroller: Scroller): void {
    if (this.isSelectionMode || this.isSearchMode ||
      this.isCategoryPopupVisible || this.isSortPopupVisible) {
      if (this.isHeaderHidden) {
        this.isHeaderHidden = false;
      }
      return;
    }
    const currentY: number = scroller.currentOffset()?.yOffset ?? 0;
    if (currentY <= 24) {
      this.scrollDeltaAccumulator = 0;
      if (this.isHeaderHidden) {
        this.isHeaderHidden = false;
      }
      return;
    }
    if (scrollOffset > 0) {
      this.scrollDeltaAccumulator = this.scrollDeltaAccumulator > 0 ?
        this.scrollDeltaAccumulator + scrollOffset : scrollOffset;
      if (this.scrollDeltaAccumulator > 18 && !this.isHeaderHidden) {
        this.isHeaderHidden = true;
      }
    } else if (scrollOffset < 0) {
      this.scrollDeltaAccumulator = this.scrollDeltaAccumulator < 0 ?
        this.scrollDeltaAccumulator + scrollOffset : scrollOffset;
      if (this.scrollDeltaAccumulator < -14 && this.isHeaderHidden) {
        this.isHeaderHidden = false;
      }
    }
  }

  private selectedNormalArchiveIds(): Array<string> {
    return this.selectedArchiveIds.filter((id: string) => id.length > 0 && !isTankoubonId(id));
  }

  @Builder
  private selectionActionDock() {
    Row({ space: 8 }) {
      Row({ space: 8 }) {
        if (this.isBatchDeleting) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color($r('app.color.error'))
          Text(`${localized('正在删除')} ${this.batchDeleteDone}/${this.batchDeleteTotal}…`)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
        } else {
          Text(`${localized('已选')} ${this.selectedArchiveIds.length}`)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_secondary'))
        }
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)

      Button() {
        Row({ space: 5 }) {
          Image($r('app.media.icon_category'))
            .width(15)
            .height(15)
            .renderMode(ImageRenderMode.Template)
            .fillColor(this.selectedNormalArchiveIds().length > 0 && !this.isBatchDeleting ?
              Color.White : $r('app.color.accent_text'))
          Text(localized('加入单行本', 'Tankoubon'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.selectedNormalArchiveIds().length > 0 && !this.isBatchDeleting ?
              Color.White : $r('app.color.accent_text'))
        }
        .padding({ left: 13, right: 13 })
      }
      .height(40)
      .borderRadius(20)
      .backgroundColor(this.selectedNormalArchiveIds().length > 0 && !this.isBatchDeleting ?
        $r('app.color.accent') : $r('app.color.accent_soft'))
      .enabled(this.selectedNormalArchiveIds().length > 0 && !this.isBatchDeleting)
      .accessibilityText(localized('将选中档案加入单行本', 'Add selected archives to tankoubon'))
      .onClick(() => {
        this.isTankoubonPickerVisible = true;
      })

      Button() {
        Row({ space: 5 }) {
          Image($r('app.media.icon_trash'))
            .width(15)
            .height(15)
            .renderMode(ImageRenderMode.Template)
            .fillColor(this.selectedArchiveIds.length > 0 && !this.isBatchDeleting ?
              Color.White : $r('app.color.error'))
          Text(localized('删除'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.selectedArchiveIds.length > 0 && !this.isBatchDeleting ?
              Color.White : $r('app.color.error'))
        }
        .padding({ left: 13, right: 13 })
      }
      .height(40)
      .borderRadius(20)
      .backgroundColor(this.selectedArchiveIds.length > 0 && !this.isBatchDeleting ?
        $r('app.color.error') : $r('app.color.error_soft'))
      .enabled(this.selectedArchiveIds.length > 0 && !this.isBatchDeleting)
      .accessibilityText(localized('删除选中档案'))
      .onClick(() => {
        this.confirmBatchDelete();
      })
    }
    .width('100%')
    .constraintSize({ maxWidth: 520 })
    .padding({ left: 16, right: 10, top: 8, bottom: 8 })
    .margin({ left: 16, right: 16, bottom: 14 })
    .borderRadius(30)
    .backgroundColor($r('app.color.surface_glass'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 26, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 8 })
  }

  @Builder
  private floatingBottomDock() {
    Row({ space: 4 }) {
      this.dockItem($r('app.media.icon_category'), localized('书库'), true, (): void => {
        this.isHeaderHidden = false;
        this.scrollDeltaAccumulator = 0;
        if (this.gridLayout) {
          this.gridScroller.scrollEdge(Edge.Top);
        } else {
          this.listScroller.scrollEdge(Edge.Top);
        }
      })
      this.dockItem($r('app.media.icon_history'), localized('历史'), false, (): void => {
        this.pathStack.pushPath({
          name: 'History',
          param: new Object()
        });
      })
      this.dockItem($r('app.media.icon_random'), localized('随机'), false, (): void => {
        this.pathStack.pushPath({
          name: 'RandomArchives',
          param: new Object()
        });
      })
      this.dockItem($r('app.media.icon_download'), localized('已下载'), false, (): void => {
        this.pathStack.pushPath({
          name: 'DownloadedArchives',
          param: new Object()
        });
      })
    }
    .width('100%')
    .constraintSize({ maxWidth: 368 })
    .padding({ left: 8, right: 8, top: 6, bottom: 6 })
    .margin({ left: 20, right: 20, bottom: 14 })
    .borderRadius(30)
    .backgroundColor($r('app.color.surface_glass'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 26, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 8 })
  }

  @Builder
  private dockItem(icon: Resource, label: string, active: boolean, onTap: () => void) {
    Column({ space: 3 }) {
      Image(icon)
        .width(20)
        .height(20)
        .renderMode(ImageRenderMode.Template)
        .fillColor(active ? $r('app.color.accent') : $r('app.color.text_secondary'))
      Text(label)
        .fontSize(10.5)
        .fontWeight(active ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(active ? $r('app.color.accent_text') : $r('app.color.text_secondary'))
        .maxLines(1)
        .hitTestBehavior(HitTestMode.None)
    }
    .layoutWeight(1)
    .height(48)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .borderRadius(24)
    .backgroundColor(active ? $r('app.color.accent_soft') : Color.Transparent)
    .accessibilityText(label)
    .onClick(() => {
      onTap();
    })
  }

  @Builder
  private categoryPopup() {
    Column({ space: 4 }) {
      Text(localized('分类'))
        .copyOption(CopyOptions.LocalDevice)
        .fontSize(14)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })

      List({ space: 2 }) {
        ListItem() {
          this.categoryPopupOption(localized('全部'), '', false)
        }
        ListItem() {
          this.categoryPopupOption(localized('单行本', 'Tankoubons'), TANKOUBON_CATEGORY_ID, false)
        }
        ForEach(this.categories, (category: CategoryItem) => {
          ListItem() {
            this.categoryPopupOption(
              category.name,
              category.id,
              this.bookmarkCategoryId === category.id
            )
          }
        }, (category: CategoryItem) =>
          `category-popup-${category.id}-${category.name}-${this.bookmarkCategoryId === category.id}`)
      }
      .width('100%')
      .height(Math.min((this.categories.length + 2) * 44, 320))
      .scrollBar(BarState.Auto)

      Divider()
        .color($r('app.color.divider'))
        .margin({ top: 4, bottom: 2 })

      Row({ space: 8 }) {
        Image($r('app.media.icon_category'))
          .width(15)
          .height(15)
          .renderMode(ImageRenderMode.Template)
          .fillColor($r('app.color.accent_text'))
        Text(localized('管理分类与收藏夹'))
          .fontSize(13.5)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.accent_text'))
          .layoutWeight(1)
      }
      .width('100%')
      .height(40)
      .padding({ left: 10, right: 10 })
      .borderRadius(10)
      .backgroundColor($r('app.color.accent_soft'))
      .onClick(() => {
        this.isCategoryPopupVisible = false;
        this.pathStack.pushPath({
          name: 'CategoryManage',
          param: new Object()
        });
      })
    }
    .width(248)
    .padding(8)
  }

  @Builder
  private categoryPopupOption(label: string, categoryId: string, isBookmark: boolean) {
    Row({ space: 8 }) {
      if (isBookmark) {
        Image($r('app.media.icon_bookmark_filled'))
          .width(13)
          .height(13)
          .renderMode(ImageRenderMode.Template)
          .fillColor($r('app.color.tag_language_text'))
          .hitTestBehavior(HitTestMode.None)
      }
      Text(label)
        .copyOption(CopyOptions.LocalDevice)
        .fontSize(15)
        .fontColor(this.selectedCategoryId === categoryId ?
          $r('app.color.accent_text') : $r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .hitTestBehavior(HitTestMode.None)
      if (this.selectedCategoryId === categoryId) {
        Text('✓')
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.accent'))
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height(42)
    .padding({ left: 10, right: 10 })
    .borderRadius(10)
    .backgroundColor(this.selectedCategoryId === categoryId ?
      $r('app.color.accent_soft') : Color.Transparent)
    .accessibilityText(label)
    .accessibilityChecked(this.selectedCategoryId === categoryId)
    .onClick(() => {
      this.isCategoryPopupVisible = false;
      this.selectCategory(categoryId, label);
    })
  }

  @Builder
  private sortPopup() {
    Column({ space: 6 }) {
      Row() {
        Text(localized('排序方式'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(14)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        Text(localized(this.sortAscending ? '升序' : '降序'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(13)
          .fontColor($r('app.color.text_tertiary'))
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 6, bottom: 4 })

      List({ space: 2 }) {
        ForEach(this.sortModeLabels(), (label: string, index: number) => {
          ListItem() {
            this.sortPopupOption(label, index)
          }
        }, (label: string, index: number) => `sort-popup-${index}-${label}`)
      }
      .width('100%')
      .height(308)
      .scrollBar(BarState.Auto)

      Row({ space: 8 }) {
        Button(`${localized('升序')} ↑`)
          .height(38)
          .borderRadius(19)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.sortAscending ? Color.White : $r('app.color.accent_text'))
          .backgroundColor(this.sortAscending ?
            $r('app.color.accent') : $r('app.color.accent_soft'))
          .layoutWeight(1)
          .onClick(() => {
            this.applySortDirection(true);
          })
        Button(`${localized('降序')} ↓`)
          .height(38)
          .borderRadius(19)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.sortAscending ? $r('app.color.accent_text') : Color.White)
          .backgroundColor(this.sortAscending ?
            $r('app.color.accent_soft') : $r('app.color.accent'))
          .layoutWeight(1)
          .onClick(() => {
            this.applySortDirection(false);
          })
      }
      .width('100%')
      .padding({ top: 4 })
    }
    .width(256)
    .padding(10)
  }

  @Builder
  private sortPopupOption(label: string, index: number) {
    Row({ space: 8 }) {
      Text(label)
        .copyOption(CopyOptions.LocalDevice)
        .fontSize(15)
        .fontColor(this.sortModeIndex === index ?
          $r('app.color.accent_text') : $r('app.color.text_primary'))
        .layoutWeight(1)
        .hitTestBehavior(HitTestMode.None)
      if (this.sortModeIndex === index) {
        Text('✓')
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.accent'))
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width('100%')
    .height(42)
    .padding({ left: 10, right: 10 })
    .borderRadius(10)
    .backgroundColor(this.sortModeIndex === index ?
      $r('app.color.accent_soft') : Color.Transparent)
    .accessibilityText(label)
    .accessibilityChecked(this.sortModeIndex === index)
    .onClick(() => {
      this.sortModeIndex = index;
      // Newest first for the date sort, A-Z for the rest; the user can flip it.
      this.sortAscending = index !== 0;
      this.isSortPopupVisible = false;
      this.saveLibrarySettings();
      // The order is the server's, so changing it means fetching again from the
      // first page rather than reordering what happens to be loaded. The search
      // text is kept: reordering the results of a search should not drop it.
      this.reloadLibrary(false);
    })
  }

  @Builder
  private archiveRow(archive: ArchiveItem) {
    Row({ space: 14 }) {
      ArchiveSelectionCheckCircle({ archiveId: archive.id })

      ArchiveCoverView({
        archiveId: archive.id,
        fileExtension: archive.fileExtension,
        serverUrl: this.serverUrl,
        apiKey: this.apiKey,
        coverWidth: 72,
        coverHeight: 100,
        coverRadius: 12,
        cropCover: this.coverCrop
      })

      Column({ space: 6 }) {
        Row({ space: 8 }) {
          Text(archive.title)
            .fontSize(15.5)
            .lineHeight(21)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .hitTestBehavior(HitTestMode.None)
          ArchiveNewBadge({ archive: archive })
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)

        Text(archive.displayTags.length > 0 ?
          archive.displayTags : $r('app.string.no_tags'))
          .fontSize(12)
          .fontColor($r('app.color.text_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .hitTestBehavior(HitTestMode.None)

        ArchiveProgressText({ archive: archive, fontSize: 12 })

        if (archive.progress > 0 && archive.pageCount > 0) {
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width('100%')
              .height(4)
              .backgroundColor($r('app.color.surface_muted'))
              .borderRadius(2)
            Row()
              .width(`${Math.min(archive.progressRatio * 100, 100)}%`)
              .height(4)
              .backgroundColor(archive.readingState === 2 ?
                $r('app.color.success') : $r('app.color.accent'))
              .borderRadius(2)
          }
          .width('100%')
          .height(4)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Image($r('app.media.icon_chevron_right'))
        .width(16)
        .height(16)
        .renderMode(ImageRenderMode.Template)
        .fillColor($r('app.color.text_tertiary'))
    }
    .width('100%')
    .padding(12)
    .backgroundColor($r('app.color.surface'))
    .borderRadius(16)
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
  }

  private async restoreConfig(): Promise<void> {
    try {
      const config: ServerConfig = await this.repository().load();
      this.serverUrl = config.serverUrl;
      this.apiKey = config.apiKey;
      if (config.serverUrl.length > 0) {
        this.restoreCachedLibrary(config.serverUrl);
        // The cached index is already usable, so the up-to-date one is fetched
        // in the background instead of making the user wait for the network.
        this.refreshLibraryOnStartup();
      } else {
        this.libraryError = localized('请先在设置中配置服务器，然后点击刷新获取档案索引');
      }
    } catch (error) {
      this.libraryError = localized('请先在设置中配置服务器，然后点击刷新获取档案索引');
    }
  }

  private async connectAndSave(): Promise<void> {
    await this.connect(true);
  }

  private async connect(saveAfterSuccess: boolean): Promise<void> {
    if (this.isLoading) {
      return;
    }
    if (this.serverUrl.trim().length === 0) {
      this.errorMessage = localized('请输入 LANraragi 服务器地址');
      return;
    }

    this.isLoading = true;
    this.errorMessage = '';
    try {
      const normalizedUrl: string =
        LanraragiApiClient.normalizeServerUrl(this.serverUrl);
      const client: LanraragiApiClient =
        new LanraragiApiClient(normalizedUrl, this.apiKey);
      await client.fetchServerInfo();
      if (saveAfterSuccess) {
        await this.repository().save(new ServerConfig(normalizedUrl, this.apiKey));
      }
      this.serverUrl = normalizedUrl;
      await this.loadLibrary(client);
    } catch (error) {
      this.errorMessage = this.describeError(error);
    } finally {
      this.isLoading = false;
    }
  }

  private async reloadLibrary(resetView: boolean = true): Promise<void> {
    if (this.serverUrl.length === 0) {
      this.libraryError = localized('请先在设置中配置服务器');
      return;
    }
    try {
      const client: LanraragiApiClient =
        new LanraragiApiClient(this.serverUrl, this.apiKey);
      await this.loadLibrary(client, false, resetView);
    } catch (error) {
      this.libraryError = this.describeError(error);
    }
  }

  /**
   * Fetches the index right after startup, keeping the cached one on screen.
   *
   * The cached index is shown first so the library is usable immediately; the
   * server's copy then replaces it in place. Nothing here waits for the user.
   */
  private async refreshLibraryOnStartup(): Promise<void> {
    if (this.isLibraryRefreshing || this.isLibraryLoading) {
      return;
    }
    this.isLibraryRefreshing = true;
    try {
      const client: LanraragiApiClient =
        new LanraragiApiClient(this.serverUrl, this.apiKey);
      await this.loadLibrary(client, true);
    } finally {
      this.isLibraryRefreshing = false;
    }
  }

  /**
   * Loads the full index.
   *
   * `silent` marks a refresh that runs while the user is already looking at a
   * library: it must not swap the page for the loading state, and a failure must
   * leave the cached content alone instead of replacing it with an error.
   *
   * It also must not clear what is on screen. An explicit refresh used to empty
   * the grid and show the loading screen for the whole request — tens of seconds
   * on a large library — even though a usable list was already there from the
   * cache. Now the list stays readable and clickable throughout: only an empty
   * library shows the loading state, and the new listing is installed in one step
   * when it arrives.
   *
   * The listing is fetched in one request rather than in pages, because the
   * search endpoint caps every page at the server's `archives_per_page` setting
   * and ignores the requested length; on this server that would mean ~90 requests
   * to rebuild the library, which is slower in total than asking once.
   */
  private async loadLibrary(client: LanraragiApiClient, silent: boolean = false,
    resetView: boolean = true): Promise<void> {
    this.libraryNotice = '';
    // A refresh starts the listing over, so the filter state goes back to
    // "everything" here, once, rather than on every page that follows.
    if (resetView) {
      this.selectedCategoryId = '';
      this.selectedCategoryName = '全部';
      this.searchText = '';
    }
    // A new listing always starts from the first page. `totalCount` is left
    // alone for a silent refresh so the header keeps describing the library
    // while the new listing is on its way, instead of dropping to zero.
    this.loadedCount = 0;
    if (resetView) {
      this.totalCount = 0;
    }
    const hadContent: boolean = this.completeArchiveIndex.length > 0;
    if (!silent) {
      this.libraryError = '';
      // Only an empty library gets the loading screen: with content on screen,
      // hiding it is exactly the regression this avoids.
      this.isLibraryLoading = !hadContent;
      if (hadContent) {
        this.libraryNotice = localized('正在刷新档案库…');
      }
    }
    let failure: string = '';
    const requestId: number = ++this.libraryRequestId;
    let firstPage: ArchiveIndexPageResult = new ArchiveIndexPageResult([], 0);
    let loadedCategories: Array<CategoryItem> = this.categories;
    const sortBy: string = this.serverSortKey();
    const descending: boolean = !this.sortAscending;
    const filter: string = this.searchText.trim();
    const categoryId: string = this.selectedCategoryId;
    try {
      await this.ensureServerPageSize(client);
      firstPage = await client.fetchArchiveIndexPage(
        0, this.pageSize(), sortBy, descending, filter, categoryId);
      try {
        loadedCategories = await client.fetchCategories();
      } catch (error) {
        // Keep the last local category list if only the category request fails.
      }
      try {
        this.bookmarkCategoryId = await client.fetchBookmarkLink();
      } catch (error) {
        // Bookmark link is optional on older servers.
      }
      if (requestId !== this.libraryRequestId) {
        // Another listing was started while this one was in flight.
        return;
      }
      await this.installLibrary(firstPage, loadedCategories, silent, sortBy, descending, filter,
        categoryId);
    } catch (error) {
      failure = this.describeError(error);
      AppLog.error('library', `load failed: ${AppLog.describe(error)}`);
    } finally {
      if (!silent) {
        this.isLibraryLoading = false;
      }
    }
    if (failure.length === 0) {
      this.libraryNotice = '';
      return;
    }
    if (silent && this.completeArchiveIndex.length > 0) {
      // There is something to read on screen, so the failure is reported as a
      // hint line rather than by hiding the library. A toast cannot be used
      // here: during startup the window is not focusable yet and the system
      // silently drops it.
      this.libraryNotice = localized('无法刷新档案库，正在显示本地缓存');
    } else {
      this.libraryError = failure;
    }
  }

  /** How many entries a page holds, as the server defines it. */
  private pageSize(): number {
    // The server caps every page at its own `archives_per_page` and ignores a
    // larger request, so when that setting could not be read the client asks for
    // more than any page and lets the server decide. A fixed fallback would
    // request less than the server is willing to send — a library configured for
    // 500 a page would then arrive 100 at a time.
    return this.serverPageSize > 0 ? this.serverPageSize : PAGE_SIZE_PROBE;
  }

  /**
   * Reads the server's page size once.
   *
   * Asking for a number the server will not honor just makes the client's idea
   * of a page disagree with what arrives, so the size comes from the server.
   * Failure is not fatal: the fallback keeps paging working.
   */
  private async ensureServerPageSize(client: LanraragiApiClient): Promise<void> {
    if (this.serverPageSize > 0) {
      return;
    }
    try {
      const info: ServerInfo = await client.fetchServerInfo();
      if (info.archivesPerPage > 0) {
        this.serverPageSize = info.archivesPerPage;
      }
    } catch (error) {
      AppLog.warn('library', `page size unknown: ${AppLog.describe(error)}`);
    }
  }

  /** The `sortby` value the search endpoint expects for the selected sort. */
  private serverSortKey(): string {
    switch (this.sortModeIndex) {
      case 1:
        return 'title';
      case 2:
        return 'pages';
      case 3:
        return 'artist';
      case 4:
        return 'group';
      case 5:
        return 'event';
      case 6:
        return 'series';
      case 7:
        return 'character';
      case 8:
        return 'parody';
      default:
        // Also the default the server itself uses.
        return 'date_added';
    }
  }

  /**
   * Fetches the next page and appends it.
   *
   * Called when the user reaches the end of the list. Ordering, filtering and
   * searching are all server-side, so appending keeps the list in the order the
   * server returned instead of one the client has to recompute.
   */
  private async loadNextPage(): Promise<void> {
    if (this.isLoadingMore || this.loadedCount >= this.totalCount ||
      this.serverUrl.length === 0) {
      return;
    }
    const requestId: number = this.libraryRequestId;
    this.isLoadingMore = true;
    // Shown for the whole fetch and held briefly afterwards (see the constant),
    // so it is visible even when the page comes back almost immediately.
    this.cancelIndicatorDelay();
    this.showLoadingIndicator = true;
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      const page: ArchiveIndexPageResult = await client.fetchArchiveIndexPage(
        this.loadedCount, this.pageSize(), this.serverSortKey(),
        !this.sortAscending, this.searchText.trim(), this.selectedCategoryId);
      if (requestId !== this.libraryRequestId) {
        // The listing was replaced while this page was loading, so its rows
        // belong to a query the user has already moved on from.
        AppLog.detail('library', `dropped page for stale request ${requestId}`);
        return;
      }
      this.appendPage(page);
    } catch (error) {
      AppLog.warn('library', `page at ${this.loadedCount} failed: ${AppLog.describe(error)}`);
      this.libraryNotice = localized('加载更多档案失败');
    } finally {
      this.isLoadingMore = false;
      this.indicatorDelayTimer = setTimeout(() => {
        this.indicatorDelayTimer = -1;
        this.showLoadingIndicator = false;
      }, INDICATOR_LEAST_VISIBLE_MS);
    }
  }

  /** Clears a pending indicator timer, if one is running. */
  private cancelIndicatorDelay(): void {
    if (this.indicatorDelayTimer >= 0) {
      clearTimeout(this.indicatorDelayTimer);
      this.indicatorDelayTimer = -1;
    }
  }

  /**
   * Adds a page to the list and to the local lookup.
   *
   * The lookup is what progress updates and the reader resolve archives through,
   * so a page that only reached the data source would be unopenable.
   */
  private appendPage(page: ArchiveIndexPageResult): void {
    if (page.archives.length === 0) {
      this.totalCount = this.loadedCount;
      return;
    }
    // Progress recorded while this page was in flight is newer than the server's
    // copy, so it is applied before the rows become visible.
    this.mergePendingProgress(page.archives);
    const isUnfiltered: boolean =
      this.searchText.trim().length === 0 && this.selectedCategoryId.length === 0;
    const existingAllIds: Set<string> = new Set<string>();
    for (let index: number = 0; index < this.allArchives.length; index += 1) {
      existingAllIds.add(this.allArchives[index].id);
    }
    const existingCompleteIds: Set<string> = new Set<string>();
    if (isUnfiltered) {
      for (let index: number = 0; index < this.completeArchiveIndex.length; index += 1) {
        existingCompleteIds.add(this.completeArchiveIndex[index].id);
      }
    }
    const uniqueNew: Array<ArchiveItem> = [];
    for (let index: number = 0; index < page.archives.length; index += 1) {
      const archive: ArchiveItem = page.archives[index];
      this.archiveById.set(archive.id, archive);
      if (!existingAllIds.has(archive.id)) {
        existingAllIds.add(archive.id);
        this.allArchives.push(archive);
        uniqueNew.push(archive);
      }
      if (isUnfiltered && this.completeArchiveIndex !== this.allArchives &&
        !existingCompleteIds.has(archive.id)) {
        existingCompleteIds.add(archive.id);
        this.completeArchiveIndex.push(archive);
      }
    }
    this.loadedCount += page.archives.length;
    this.totalCount = page.total > 0 ? page.total : this.loadedCount;
    if (isUnfiltered) {
      this.fullLibraryTotalCount = this.totalCount;
    }
    const toAppend: Array<ArchiveItem> = this.hideCompleted ?
      uniqueNew.filter((archive: ArchiveItem) => archive.readingState !== 2) :
      uniqueNew;
    this.archiveDataSource.append(toAppend);
    this.visibleArchiveCount = this.archiveDataSource.totalCount();
    AppLog.detail('library', `page appended: ${this.loadedCount}/${this.totalCount}`);
  }

  /**
   * Publishes a freshly fetched library.
   *
   * The filter state is reset here and only here: a background refresh that
   * happens to land while someone is browsing must not throw away what they
   * selected.
   */
  private async installLibrary(firstPage: ArchiveIndexPageResult,
    categories: Array<CategoryItem>, silent: boolean, sortBy: string, descending: boolean,
    filter: string, categoryId: string): Promise<void> {
    const archives: Array<ArchiveItem> = firstPage.archives;
    const isUnfilteredLibrary: boolean = filter.length === 0 && categoryId.length === 0;
    if (isUnfilteredLibrary) {
      this.completeArchiveIndex = archives.slice();
    }
    this.allArchives = archives.slice();
    this.categories = categories;
    this.loadedCount = archives.length;
    this.totalCount = firstPage.total;
    if (isUnfilteredLibrary) {
      this.fullLibraryTotalCount = firstPage.total;
    }
    this.reindexArchiveLookup(isUnfilteredLibrary ? archives : this.completeArchiveIndex.concat(archives));
    // Positions recorded while this refresh was in flight are newer than what
    // the server just reported, so they are folded into the new instances
    // before the overlay is dropped.
    this.mergePendingProgress(archives);
    if (isUnfilteredLibrary) {
      try {
        this.indexCacheRepository(this.serverUrl).save(archives, categories);
        // The rows above are in the index that was just written, so the overlay
        // no longer holds anything the index does not.
        this.pendingProgress = {};
        this.pendingReadTimes = {};
        await this.progressOverlayRepository().clear();
      } catch (error) {
        // A successful refresh remains usable if local index persistence fails.
      }
    }
    this.applyArchiveFilter();
    this.libraryError = '';
    AppLog.info('library',
      `first page ${archives.length}/${this.totalCount}, sort=${sortBy} desc=${descending}` +
      ` filter="${filter}" category="${categoryId}"` +
      `${silent ? ' (background refresh)' : ''}`);
  }

  /**
   * The strip shown under the last row while another page is on its way.
   *
   * It only appears when there is more to fetch, so the end of the library
   * reads as an end rather than as a stall. The spinner is always spinning, so
   * a page that is slow to arrive still looks like progress.
   */
  @Builder
  private loadingMoreIndicator() {
    Row({ space: 8 }) {
      LoadingProgress()
        .width(16)
        .height(16)
        .color($r('app.color.accent'))
      Text(localized('加载中…'))
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_secondary'))
    }
    .padding({ left: 14, right: 14, top: 7, bottom: 7 })
    .backgroundColor($r('app.color.surface_glass'))
    .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(99)
    .margin({ bottom: this.isSearchMode ? 14 : 84 })
    .transition(TransitionEffect.OPACITY.animation({ duration: 220, curve: Curve.EaseOut }))
  }

  /**
   * Cancels anything still scheduled for this page.
   *
   * Two of the timers only redraw or debounce a query, so dropping them is
   * enough. The progress one is a pending disk write: clearing it without
   * flushing would lose the last page turn of the session, so it is written out
   * here instead.
   */
  aboutToDisappear(): void {
    if (this.indicatorDelayTimer >= 0) {
      clearTimeout(this.indicatorDelayTimer);
      this.indicatorDelayTimer = -1;
    }
    if (this.searchDebounceTimer >= 0) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = -1;
    }
    if (this.progressPersistTimer >= 0) {
      clearTimeout(this.progressPersistTimer);
      this.progressPersistTimer = -1;
      this.progressOverlayRepository().save(this.pendingProgress, this.pendingReadTimes)
        .catch(() => {});
    }
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (error) {
      // A message that cannot be displayed must not affect the library.
    }
  }

  private restoreCachedLibrary(serverUrl: string): void {
    const cached: CachedLibraryIndex | undefined =
      this.indexCacheRepository(serverUrl).load();
    if (cached === undefined || cached.archives.length === 0) {
      this.completeArchiveIndex = [];
      this.allArchives = [];
      this.categories = [];
      this.archiveDataSource.replace([]);
      this.visibleArchiveCount = 0;
      this.libraryError = localized('暂无本地档案索引，请点击右上角刷新');
      return;
    }
    const seenIds: Set<string> = new Set<string>();
    const uniqueCached: Array<ArchiveItem> = [];
    for (let index: number = 0; index < cached.archives.length; index += 1) {
      const archive: ArchiveItem = cached.archives[index];
      if (!seenIds.has(archive.id)) {
        seenIds.add(archive.id);
        uniqueCached.push(archive);
      }
    }
    this.completeArchiveIndex = uniqueCached.slice();
    this.allArchives = uniqueCached.slice();
    this.categories = cached.categories;
    this.totalCount = uniqueCached.length;
    this.loadedCount = uniqueCached.length;
    this.selectedCategoryId = '';
    this.selectedCategoryName = '全部';
    this.searchText = '';
    this.libraryError = '';
    this.reindexArchiveLookup(uniqueCached);
    this.applyArchiveFilter();
    // Positions written after the index snapshot are applied on top of it.
    this.applyProgressOverlay().catch(() => {});
  }

  private reindexArchiveLookup(archives: Array<ArchiveItem>): void {
    this.archiveById = new Map<string, ArchiveItem>();
    for (let index: number = 0; index < archives.length; index += 1) {
      this.archiveById.set(archives[index].id, archives[index]);
    }
  }

  /**
   * Folds locally recorded progress into freshly loaded archives.
   *
   * The overlay only covers the window between a page turn and the next full
   * refresh, so every entry in it is newer than the server's own numbers: page
   * positions are taken as a maximum and read times only ever move forward.
   */
  private mergePendingProgress(archives: Array<ArchiveItem>): void {
    for (let index: number = 0; index < archives.length; index += 1) {
      const archive: ArchiveItem = archives[index];
      const page: number | undefined = this.pendingProgress[archive.id];
      if (page !== undefined && Number.isFinite(page) && page > archive.progress) {
        archive.setProgress(page);
      }
      const readAt: number | undefined = this.pendingReadTimes[archive.id];
      if (readAt !== undefined && Number.isFinite(readAt) && readAt > 0) {
        archive.markReadAt(readAt);
      }
    }
  }

  /** Re-applies page positions recorded after the cached index was written. */
  private async applyProgressOverlay(): Promise<void> {
    const repository: LibraryProgressOverlayRepository = this.progressOverlayRepository();
    const overlay: Record<string, number> = await repository.load();
    const readTimes: Record<string, number> = await repository.loadReadTimes();
    AppLog.detail('overlay', `applying ${Object.keys(overlay).length} stored position(s)`);
    // Merged rather than assigned: this runs while the reader may already be
    // open, and a page turned during the load would be dropped by an assignment
    // until the overlay was written again. The larger position wins either way.
    Object.keys(overlay).forEach((archiveId: string) => {
      const stored: number = overlay[archiveId];
      const current: number | undefined = this.pendingProgress[archiveId];
      if (current === undefined || stored > current) {
        this.pendingProgress[archiveId] = stored;
      }
    });
    Object.keys(readTimes).forEach((archiveId: string) => {
      const stored: number = readTimes[archiveId];
      const current: number | undefined = this.pendingReadTimes[archiveId];
      if (current === undefined || stored > current) {
        this.pendingReadTimes[archiveId] = stored;
      }
    });
    let applied: boolean = false;
    this.archiveById.forEach((archive: ArchiveItem, archiveId: string) => {
      const page: number | undefined = overlay[archiveId];
      // Only ever moves forward: an overlay written before the index was
      // refreshed must not undo a position the server already reports as newer.
      if (page !== undefined && Number.isFinite(page) && page > archive.progress) {
        archive.setProgress(page);
        applied = true;
      }
      const readAt: number | undefined = readTimes[archiveId];
      if (readAt !== undefined && Number.isFinite(readAt) && readAt > 0) {
        // Only raises the stored value, so a newer server timestamp wins.
        archive.markReadAt(readAt);
      }
    });
    // Rebuilt whenever a position was applied: this runs after the first layout
    // as well, and the rows read their values when they were built.
    if (applied) {
      this.applyArchiveFilter();
    }
  }

  /**
   * Archives belonging to one category.
   *
   * The category list only carries archive IDs for static categories: LANraragi
   * matches a dynamic category (one with a `search` rule) on the server, so its
   * `archives` field comes back empty and filtering the local index by it would
   * show nothing at all. Dynamic categories are therefore resolved through
   * `/api/search`, which returns the full archive objects.
   */
  private async archivesOfCategory(
    categoryId: string,
    category: CategoryItem
  ): Promise<Array<ArchiveItem>> {
    if (category.search.length === 0) {
      const archiveIds: Array<string> = category.archiveIds;
      const localMatches: Array<ArchiveItem> = this.completeArchiveIndex.filter((archive: ArchiveItem) => {
        return archiveIds.indexOf(archive.id) >= 0;
      });
      if (localMatches.length >= archiveIds.length || this.serverUrl.length === 0) {
        return localMatches;
      }
    }
    const client: LanraragiApiClient =
      new LanraragiApiClient(this.serverUrl, this.apiKey);
    AppLog.info('library', `category ${categoryId} "${category.search}" via /api/search`);
    const fetched: Array<ArchiveItem> = await client.fetchArchivesForCategory(categoryId);
    this.mergePendingProgress(fetched);
    return fetched;
  }

  private progressOverlayRepository(): LibraryProgressOverlayRepository {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new LibraryProgressOverlayRepository(context, this.serverUrl);
  }

  private bookmarkCategoryLabel(): string {
    for (let index: number = 0; index < this.categories.length; index += 1) {
      if (this.categories[index].id === this.bookmarkCategoryId) {
        return this.categories[index].name;
      }
    }
    return localized('收藏夹');
  }

  private async onGlobalCategoriesChanged(): Promise<void> {
    if (this.serverUrl.length === 0) {
      return;
    }
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      const refreshedCategories: Array<CategoryItem> = await client.fetchCategories();
      this.categories = refreshedCategories;
      try {
        this.bookmarkCategoryId = await client.fetchBookmarkLink();
      } catch (bookmarkError) {
        // Keep previous bookmark id if endpoint fails.
      }
      if (this.selectedCategoryId.length > 0 && this.selectedCategoryId !== TANKOUBON_CATEGORY_ID) {
        let matched: CategoryItem | undefined = undefined;
        for (let index: number = 0; index < refreshedCategories.length; index += 1) {
          if (refreshedCategories[index].id === this.selectedCategoryId) {
            matched = refreshedCategories[index];
            break;
          }
        }
        if (matched === undefined) {
          this.selectedCategoryId = '';
          this.selectedCategoryName = localized('全部');
          this.allArchives = this.completeArchiveIndex.slice();
          this.loadedCount = this.allArchives.length;
          this.totalCount = Math.max(this.fullLibraryTotalCount, this.allArchives.length);
          this.applyArchiveFilter();
        } else {
          this.selectedCategoryName = matched.name;
          this.allArchives = await this.archivesOfCategory(matched.id, matched);
          this.loadedCount = this.allArchives.length;
          this.totalCount = this.allArchives.length;
          this.applyArchiveFilter();
        }
      }
    } catch (error) {
      // Category refresh will retry on next library reload.
    }
  }

  private async onGlobalTankoubonsChanged(): Promise<void> {
    if (this.serverUrl.length === 0) {
      return;
    }
    try {
      if (this.selectedCategoryId === TANKOUBON_CATEGORY_ID) {
        const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
        const tanks: Array<ArchiveItem> = await client.fetchAllTankoubons();
        this.mergePendingProgress(tanks);
        for (let i: number = 0; i < tanks.length; i += 1) {
          this.archiveById.set(tanks[i].id, tanks[i]);
        }
        this.allArchives = tanks;
        this.loadedCount = tanks.length;
        this.totalCount = tanks.length;
        this.applyArchiveFilter();
      } else if (this.selectedCategoryId.length === 0) {
        await this.reloadLibrary(false);
      }
    } catch (error) {
      // Tankoubon view will refresh on next manual reload.
    }
  }

  private async selectCategory(categoryId: string, categoryName: string): Promise<void> {
    if (this.isLibraryLoading || categoryId === this.selectedCategoryId) {
      return;
    }
    if (this.isSelectionMode) {
      this.exitSelectionMode();
    }
    this.isLibraryLoading = true;
    this.libraryError = '';
    this.searchText = '';
    try {
      if (categoryId.length === 0) {
        this.allArchives = this.completeArchiveIndex.slice();
      } else if (categoryId === TANKOUBON_CATEGORY_ID) {
        if (this.serverUrl.length === 0) {
          throw new Error(localized('请先在设置中配置服务器'));
        }
        const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
        const tanks: Array<ArchiveItem> = await client.fetchAllTankoubons();
        this.mergePendingProgress(tanks);
        for (let i: number = 0; i < tanks.length; i += 1) {
          this.archiveById.set(tanks[i].id, tanks[i]);
        }
        this.allArchives = tanks;
      } else {
        let selectedCategory: CategoryItem | undefined = undefined;
        for (let index: number = 0; index < this.categories.length; index += 1) {
          if (this.categories[index].id === categoryId) {
            selectedCategory = this.categories[index];
            break;
          }
        }
        if (selectedCategory === undefined) {
          throw new Error(localized('本地分类信息不存在，请手动刷新书库'));
        }
        this.allArchives = await this.archivesOfCategory(categoryId, selectedCategory);
      }
      this.selectedCategoryId = categoryId;
      this.selectedCategoryName = categoryName;
      // This view comes from a category listing that was already fetched in full
      // (`start=-1`), so there is nothing left to page in. Leaving the counters
      // describing the previous full-library view made the end of the list look
      // reachable, and the "next page" then appended rows that were already on
      // screen — duplicate ids, and duplicate LazyForEach keys with them.
      this.loadedCount = this.allArchives.length;
      this.totalCount = categoryId.length === 0 ?
        Math.max(this.fullLibraryTotalCount, this.allArchives.length) :
        this.allArchives.length;
      // Served whole, so any page request still in flight for the previous view
      // must not be appended here.
      this.libraryRequestId += 1;
      this.applyArchiveFilter();
    } catch (error) {
      this.libraryError = this.describeError(error);
    } finally {
      this.isLibraryLoading = false;
    }
  }

  /**
   * Re-runs the search after a short pause in typing.
   *
   * The search itself is a server request, so it is debounced rather than fired
   * per keystroke. It is also silent: the previous results stay on screen while
   * it runs, so the grid does not blink on every character.
   */
  private scheduleArchiveFilter(): void {
    if (this.searchDebounceTimer >= 0) {
      clearTimeout(this.searchDebounceTimer);
    }
    this.searchDebounceTimer = setTimeout(() => {
      this.searchDebounceTimer = -1;
      this.runServerSearch();
    }, 250);
  }

  /**
   * Searches the whole library through the server.
   *
   * The client only holds the pages it has loaded, so a local search would
   * quietly miss everything below the fold. The endpoint matches both tags and
   * titles, which is what the search box has always promised.
   */
  private async runServerSearch(): Promise<void> {
    if (this.serverUrl.length === 0) {
      return;
    }
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      this.libraryNotice = localized('正在搜索…');
      // resetView stays off: it would clear the query that was just typed.
      await this.loadLibrary(client, true, false);
    } catch (error) {
      AppLog.warn('library', `search failed: ${AppLog.describe(error)}`);
    }
  }

  /**
   * Applies the parts of the view the client still owns.
   *
   * Searching, ordering and category selection are all server-side now, so this
   * only re-applies the local "hide read" filter and republishes the rows. The
   * order of the list is the order the pages arrived in.
   */
  private applyArchiveFilter(): void {
    const seenIds: Set<string> = new Set<string>();
    let filtered: Array<ArchiveItem> = [];
    for (let index: number = 0; index < this.allArchives.length; index += 1) {
      const archive: ArchiveItem = this.allArchives[index];
      if (!seenIds.has(archive.id)) {
        seenIds.add(archive.id);
        filtered.push(archive);
      }
    }
    if (this.hideCompleted) {
      filtered = filtered.filter((archive: ArchiveItem) => {
        return archive.readingState !== 2;
      });
    }
    this.archiveDataSource.replace(filtered);
    this.visibleArchiveCount = filtered.length;
  }

  private enterSearchMode(): void {
    this.isCategoryPopupVisible = false;
    this.isSortPopupVisible = false;
    this.isHeaderHidden = false;
    this.scrollDeltaAccumulator = 0;
    this.searchText = '';
    this.isSearchMode = true;
    this.applyArchiveFilter();
  }

  private openSearchForTag(tag: string): void {
    this.isCategoryPopupVisible = false;
    this.isSortPopupVisible = false;
    this.isHeaderHidden = false;
    this.scrollDeltaAccumulator = 0;
    this.selectedCategoryId = '';
    this.selectedCategoryName = '全部';
    this.allArchives = this.completeArchiveIndex.slice();
    this.searchText = tag;
    this.isSearchMode = true;
    this.applyArchiveFilter();
    this.pathStack.clear();
    this.reloadLibrary(false);
  }

  private exitSearchMode(): void {
    const hadQuery: boolean = this.searchText.trim().length > 0;
    this.searchText = '';
    this.isSearchMode = false;
    this.isHeaderHidden = false;
    this.scrollDeltaAccumulator = 0;
    if (hadQuery) {
      this.allArchives = this.completeArchiveIndex.slice();
      this.applyArchiveFilter();
      this.reloadLibrary(false);
    } else {
      this.applyArchiveFilter();
    }
  }

  private applySortDirection(ascending: boolean): void {
    this.sortAscending = ascending;
    this.isSortPopupVisible = false;
    this.applyArchiveFilter();
    this.saveLibrarySettings();
    this.reloadLibrary(false);
  }

  private sortModeLabels(): Array<string> {
    // One entry per `serverSortKey` case, in the same order: the index selected
    // here is what that switch maps to a `sortby` value. Progress, read state,
    // isnew and a local shuffle are not offered because none of them can be
    // expressed as a server-side order, and the list is paged.
    return [
      localized('添加时间'),
      localized('标题'),
      localized('页数'),
      localized('艺术家'),
      localized('团体'),
      localized('活动'),
      localized('系列'),
      localized('角色'),
      localized('原作')
    ];
  }

  /** The name of the sort currently applied, for the toolbar's label. */
  private sortModeLabel(): string {
    const labels: Array<string> = this.sortModeLabels();
    const index: number = this.sortModeIndex;
    if (index < 0 || index >= labels.length) {
      return labels[0];
    }
    return labels[index];
  }


  private async refreshLibraryWindowSize(): Promise<void> {
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const mainWindow: window.Window = await window.getLastWindow(context);
      const rect = mainWindow.getWindowProperties().windowRect;
      if (rect.width > 0 && rect.height > 0) {
        this.libraryLandscape = rect.width > rect.height;
        this.updateLibraryContentWidth(rect.width);
        this.applyLibraryWindowBars();
      }
    } catch (error) {
      // The initial window size will be picked up by onAreaChange.
    }
  }

  private applyLibraryWindowBars(): void {
    if (this.readerFullscreenActive || AppStorage.get<boolean>('lanarkReaderFullscreen') === true) {
      return;
    }
    const requestId: number = ++this.libraryWindowRequestId;
    this.applyLibraryWindowBarsAsync(requestId);
  }

  private async applyLibraryWindowBarsAsync(requestId: number): Promise<void> {
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const mainWindow: window.Window = await window.getLastWindow(context);
      if (requestId !== this.libraryWindowRequestId ||
        this.readerFullscreenActive || AppStorage.get<boolean>('lanarkReaderFullscreen') === true) {
        return;
      }
      await mainWindow.setWindowLayoutFullScreen(this.libraryLandscape);
      if (requestId !== this.libraryWindowRequestId ||
        this.readerFullscreenActive || AppStorage.get<boolean>('lanarkReaderFullscreen') === true) {
        return;
      }
        await mainWindow.setSpecificSystemBarEnabled('status', !this.libraryLandscape, false);
        await mainWindow.setSpecificSystemBarEnabled('navigation', false, false);
        await mainWindow.setSpecificSystemBarEnabled('navigationIndicator', false, false);
        // The system applies bar visibility asynchronously; repeat after the transition
        // so returning from an immersive reader cannot bring the gesture pill back.
        setTimeout(() => {
          mainWindow.setSpecificSystemBarEnabled('navigationIndicator', false, false)
            .catch(() => {});
        }, 400);
      } catch (error) {
      // System bar visibility must not interrupt library browsing.
    }
  }

  private openArchiveReader(archive: ArchiveItem): void {
    // The row may still hold the instance it was built with, so the reader is
    // given the current one: it is what decides the page to open at.
    const current: ArchiveItem | undefined = this.archiveById.get(archive.id);
    this.pathStack.pushPath({
      name: 'ArchiveReader',
      param: new ReaderRouteParams(current === undefined ? archive : current, false)
    });
  }

  private updateArchiveProgress(archiveId: string, pageNumber: number): void {
    const readAt: number = Math.floor(Date.now() / 1000);
    // The grid returns the replacement instance, which then takes the place of
    // the old one in every lookup. Updating the old object in place left the row
    // showing the previous position and the next tap carrying it.
    const updated: ArchiveItem | undefined =
      this.archiveDataSource.updateProgress(archiveId, pageNumber);
    if (updated !== undefined) {
      updated.markReadAt(readAt);
      this.swapArchiveInstance(archiveId, updated);
      this.pendingReadTimes[archiveId] = updated.lastReadTime;
    } else {
      // Not in the library (deleted, or a fresh index): keep the history entry
      // rather than dropping the read time.
      this.pendingReadTimes[archiveId] = readAt;
    }
    this.pendingProgress[archiveId] = pageNumber;
    AppLog.detail('library',
      `progress ${archiveId.substring(0, 8)} -> ${pageNumber}, inGrid=${updated !== undefined}`);
    if (this.hideCompleted && updated !== undefined && updated.readingState === 2) {
      this.applyArchiveFilter();
    }
    this.scheduleProgressPersistence();
  }

  /** Points every lookup at the replacement instance. */
  private swapArchiveInstance(archiveId: string, updated: ArchiveItem): void {
    this.archiveById.set(archiveId, updated);
    for (let index: number = 0; index < this.completeArchiveIndex.length; index += 1) {
      if (this.completeArchiveIndex[index].id === archiveId) {
        this.completeArchiveIndex[index] = updated;
      }
    }
    if (this.allArchives !== this.completeArchiveIndex) {
      for (let index: number = 0; index < this.allArchives.length; index += 1) {
        if (this.allArchives[index].id === archiveId) {
          this.allArchives[index] = updated;
        }
      }
    }
  }

  private publishSelectionState(active: boolean, ids: Array<string>): void {
    this.isSelectionMode = active;
    this.selectedArchiveIds = ids;
    AppStorage.setOrCreate('lanarkSelectionMode', active);
    AppStorage.setOrCreate('lanarkSelectedIds', ids.slice());
  }

  private enterSelectionMode(): void {
    this.isCategoryPopupVisible = false;
    this.isSortPopupVisible = false;
    this.isHeaderHidden = false;
    this.scrollDeltaAccumulator = 0;
    this.publishSelectionState(true, []);
  }

  private enterSelectionModeWith(archiveId: string): void {
    this.isCategoryPopupVisible = false;
    this.isSortPopupVisible = false;
    this.isHeaderHidden = false;
    this.scrollDeltaAccumulator = 0;
    if (this.isSelectionMode) {
      this.toggleArchiveSelection(archiveId);
      return;
    }
    this.publishSelectionState(true, archiveId.length > 0 ? [archiveId] : []);
  }

  private exitSelectionMode(): void {
    this.publishSelectionState(false, []);
  }

  private toggleArchiveSelection(archiveId: string): void {
    if (this.isBatchDeleting || archiveId.length === 0) {
      return;
    }
    const existingIndex: number = this.selectedArchiveIds.indexOf(archiveId);
    const next: Array<string> = this.selectedArchiveIds.slice();
    if (existingIndex >= 0) {
      next.splice(existingIndex, 1);
    } else {
      next.push(archiveId);
    }
    this.publishSelectionState(true, next);
  }

  private isAllVisibleSelected(): boolean {
    const visible: Array<string> = this.archiveDataSource.visibleIds();
    if (visible.length === 0 || this.selectedArchiveIds.length < visible.length) {
      return false;
    }
    const selectedSet: Set<string> = new Set<string>(this.selectedArchiveIds);
    return visible.every((id: string) => selectedSet.has(id));
  }

  private toggleSelectAllVisible(): void {
    if (this.isBatchDeleting) {
      return;
    }
    if (this.isAllVisibleSelected()) {
      this.publishSelectionState(true, []);
    } else {
      this.publishSelectionState(true, this.archiveDataSource.visibleIds());
    }
  }

  private async confirmBatchDelete(): Promise<void> {
    if (this.isBatchDeleting || this.selectedArchiveIds.length === 0 ||
      this.serverUrl.length === 0) {
      return;
    }
    const targets: Array<string> = this.selectedArchiveIds.slice();
    try {
      const result: BatchDeleteDialogResult = await
        (this.getUIContext().getPromptAction().showDialog({
          title: localized(`确认删除选中的 ${targets.length} 个档案？`,
            `Delete ${targets.length} selected archives?`),
          message: localized('这些档案的文件和元数据将从服务器永久删除，同时清理本机离线副本与缓存，此操作无法撤销。'),
          buttons: [
            { text: localized('取消'), color: $r('app.color.text_secondary') },
            { text: localized('删除'), color: $r('app.color.error') }
          ]
        }) as Promise<BatchDeleteDialogResult>);
      if (result.index !== 1) {
        return;
      }
      await this.executeBatchDelete(targets);
    } catch (error) {
      // Closing or cancelling the dialog must not alter the library.
    }
  }

  private async executeBatchDelete(archiveIds: Array<string>): Promise<void> {
    if (archiveIds.length === 0 || this.serverUrl.length === 0) {
      return;
    }
    this.isBatchDeleting = true;
    this.batchDeleteDone = 0;
    this.batchDeleteTotal = archiveIds.length;
    const deletedIds: Array<string> = [];
    const failedIds: Array<string> = [];
    AppLog.warn('library', `batch delete requested for ${archiveIds.length} archive(s)`);
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      const imageCache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      const offlineCache: OfflineArchiveCache = new OfflineArchiveCache(context, this.serverUrl);
      const offlineProgressRepo: OfflineProgressRepository =
        new OfflineProgressRepository(context);

      for (let index: number = 0; index < archiveIds.length; index += 1) {
        const archiveId: string = archiveIds[index];
        try {
          await DownloadManager.cancelAndWait(archiveId);
          await client.deleteArchive(archiveId);
          imageCache.clearArchiveCover(archiveId);
          imageCache.clearArchivePagesAsync(archiveId).catch(() => {});
          offlineCache.clearArchive(archiveId);
          await offlineProgressRepo.clear(archiveId);
          deletedIds.push(archiveId);
        } catch (error) {
          AppLog.error('library',
            `batch delete failed for ${archiveId}: ${AppLog.describe(error)}`);
          failedIds.push(archiveId);
        }
        this.batchDeleteDone = index + 1;
      }

      if (deletedIds.length > 0) {
        const deletedSet: Set<string> = new Set<string>(deletedIds);
        deletedIds.forEach((archiveId: string) => {
          this.archiveById.delete(archiveId);
        });
        this.completeArchiveIndex = this.completeArchiveIndex.filter((archive: ArchiveItem) => {
          return !deletedSet.has(archive.id);
        });
        this.allArchives = this.allArchives.filter((archive: ArchiveItem) => {
          return !deletedSet.has(archive.id);
        });
        this.categories.forEach((category: CategoryItem) => {
          for (let i: number = category.archiveIds.length - 1; i >= 0; i -= 1) {
            if (deletedSet.has(category.archiveIds[i])) {
              category.archiveIds.splice(i, 1);
            }
          }
        });
        this.loadedCount = this.completeArchiveIndex.length;
        this.totalCount = Math.max(this.totalCount - deletedIds.length, this.allArchives.length);
        this.fullLibraryTotalCount = Math.max(
          this.fullLibraryTotalCount - deletedIds.length,
          this.completeArchiveIndex.length
        );
        this.applyArchiveFilter();
        try {
          this.indexCacheRepository(this.serverUrl).save(
            this.completeArchiveIndex,
            this.categories
          );
        } catch (saveError) {
          // Server deletion already succeeded; cache rewrite will recover on next refresh.
        }
        AppStorage.setOrCreate('lanarkCategoriesChangedToken', `${Date.now()}`);
      }
    } finally {
      this.isBatchDeleting = false;
      this.batchDeleteDone = 0;
      this.batchDeleteTotal = 0;
    }

    if (failedIds.length === 0) {
      this.exitSelectionMode();
      this.showToast(localized(`已删除 ${deletedIds.length} 个档案`,
        `Deleted ${deletedIds.length} archives`));
    } else if (deletedIds.length > 0) {
      this.publishSelectionState(true, failedIds);
      this.showToast(localized(`已删除 ${deletedIds.length} 个，${failedIds.length} 个删除失败`,
        `Deleted ${deletedIds.length}, ${failedIds.length} failed`));
    } else {
      this.showToast(localized('删除档案失败'));
    }
  }

  private removeDeletedArchive(archiveId: string): void {
    this.archiveById.delete(archiveId);
    this.completeArchiveIndex = this.completeArchiveIndex.filter((archive: ArchiveItem) => {
      return archive.id !== archiveId;
    });
    this.allArchives = this.allArchives.filter((archive: ArchiveItem) => {
      return archive.id !== archiveId;
    });
    this.categories.forEach((category: CategoryItem) => {
      let index: number = category.archiveIds.indexOf(archiveId);
      while (index >= 0) {
        category.archiveIds.splice(index, 1);
        index = category.archiveIds.indexOf(archiveId);
      }
    });
    this.applyArchiveFilter();
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const cache: ImageDiskCache = new ImageDiskCache(context, this.serverUrl);
      cache.clearArchiveCover(archiveId);
      // A long document holds hundreds of files, which is why this does not run
      // on the UI thread; the card is already gone either way.
      cache.clearArchivePagesAsync(archiveId).catch((error: Object) => {
        AppLog.warn('library', `page cache cleanup failed for ${archiveId}: ` +
          `${AppLog.describe(error)}`);
      });
      this.indexCacheRepository(this.serverUrl).save(
        this.completeArchiveIndex,
        this.categories
      );
      // The local side of a delete: recorded because it is where leftovers come
      // from. A card that reappears after a refresh, or disk that never shrinks,
      // is answered by whether these three steps ran.
      AppLog.warn('library',
        `archive ${archiveId} removed locally: index=${this.completeArchiveIndex.length} ` +
        `categories=${this.categories.length} cover+pages cleared`);
    } catch (error) {
      AppLog.error('library',
        `local cleanup after deleting ${archiveId} failed: ${AppLog.describe(error)}`);
      // The server deletion succeeded; local cleanup failure must not restore the card.
    }
    this.pathStack.clear();
    this.showToast(localized('档案已删除'));
  }

  private scheduleProgressPersistence(): void {
    if (this.progressPersistTimer >= 0) {
      clearTimeout(this.progressPersistTimer);
    }
    this.progressPersistTimer = setTimeout(() => {
      this.progressPersistTimer = -1;
      // Only the changed page positions are written here. The full index is
      // rewritten when the library is refreshed, not on every page turn.
      this.progressOverlayRepository().save(this.pendingProgress, this.pendingReadTimes)
        .catch(() => {});
    }, 500);
  }

  private async restoreLibrarySettings(): Promise<void> {
    try {
      const settings: LibrarySettings = await this.libraryRepository().load();
      this.applyLibrarySettings(settings);
    } catch (error) {
      // Library defaults remain available if preferences cannot be read.
    }
  }

  private applyLibrarySettings(settings: LibrarySettings): void {
    this.sortModeIndex = settings.sortModeIndex;
    this.sortAscending = settings.sortAscending;
    this.hideCompleted = settings.hideCompleted;
    this.gridLayout = settings.gridLayout;
    this.gridColumns = settings.gridColumns;
    this.coverCrop = settings.coverCrop;
    if (this.allArchives.length > 0) {
      this.applyArchiveFilter();
    }
  }

  private async saveLibrarySettings(): Promise<void> {
    try {
      await this.libraryRepository().save(new LibrarySettings(
        this.sortModeIndex,
        this.sortAscending,
        this.hideCompleted,
        this.gridLayout,
        this.gridColumns,
        this.coverCrop
      ));
    } catch (error) {
      // A sort action remains usable even when its preference cannot be saved.
    }
  }

  private effectiveGridColumns(): number {
    if (this.gridColumns > 0) {
      return this.gridColumns;
    }
    return gridColumnsForWidth(this.libraryContentWidth, 160, 12);
  }

  private gridColumnsTemplate(): string {
    const columns: number = this.effectiveGridColumns();
    return `${'1fr '.repeat(columns)}`.trim();
  }

  private updateLibraryContentWidth(widthPx: number): void {
    const widthVp: number = this.getUIContext().px2vp(widthPx);
    this.updateLibraryContentWidthVp(widthVp);
  }

  private updateLibraryContentWidthVp(widthVp: number): void {
    if (widthVp > 0 && Math.abs(widthVp - this.libraryContentWidth) > 0.5) {
      this.libraryContentWidth = widthVp;
      // Logged so the random screen's column count can be compared against it:
      // both grids derive their columns from this same measurement.
      AppLog.info('library',
        `grid ${widthVp}vp, columns=${this.effectiveGridColumns()}`);
    }
  }

  private async clearConfig(): Promise<void> {
    try {
      await this.repository().clear();
      this.applyClearedServerConfig();
      this.errorMessage = '';
    } catch (error) {
      this.errorMessage = this.describeError(error);
    }
  }

  private applyServerConfig(config: ServerConfig): void {
    if (this.isSelectionMode) {
      this.exitSelectionMode();
    }
    this.serverUrl = config.serverUrl;
    this.apiKey = config.apiKey;
    this.serverPageSize = 0;
    this.pendingProgress = {};
    this.pendingReadTimes = {};
    this.loadedCount = 0;
    this.totalCount = 0;
    this.fullLibraryTotalCount = 0;
    this.errorMessage = '';
    this.restoreCachedLibrary(config.serverUrl);
    // The library page's own aboutToAppear does not run again when the settings
    // page is popped, so a switch to another endpoint has to be followed by a
    // fetch here, or the new server's archives would never arrive and the user
    // would be left looking at a cache from the server they just left.
    this.loadLibrary(new LanraragiApiClient(config.serverUrl, config.apiKey), true)
      .catch((error: Object) => {
        this.libraryError = this.describeError(error);
      });
  }

  private applyClearedServerConfig(): void {
    if (this.isSelectionMode) {
      this.exitSelectionMode();
    }
    this.serverUrl = '';
    this.apiKey = '';
    this.serverPageSize = 0;
    this.pendingProgress = {};
    this.pendingReadTimes = {};
    this.loadedCount = 0;
    this.totalCount = 0;
    this.fullLibraryTotalCount = 0;
    this.completeArchiveIndex = [];
    this.allArchives = [];
    this.categories = [];
    this.selectedCategoryId = '';
    this.selectedCategoryName = '全部';
    this.archiveDataSource.replace([]);
    this.visibleArchiveCount = 0;
    this.searchText = '';
  }

  private repository(): ServerConfigRepository {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new ServerConfigRepository(context);
  }

  private libraryRepository(): LibrarySettingsRepository {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new LibrarySettingsRepository(context);
  }

  private indexCacheRepository(serverUrl: string): LibraryIndexCacheRepository {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new LibraryIndexCacheRepository(context, serverUrl);
  }

  private describeError(error: Object): string {
    return describeUserFacingError(error, localized('连接失败，请检查服务器地址、API Key 和网络状态'));
  }
}


