import { common } from '@kit.AbilityKit';
import { OfflineArchiveCache } from '../../data/cache/OfflineArchiveCache';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import { DownloadManager, DownloadTask } from '../../data/download/DownloadManager';
import { OfflineProgressRepository } from '../../data/download/OfflineProgressRepository';
import {
  ArchiveIndexPayload,
  ArchiveItem,
  ArchiveTocEntry,
  CategoryItem,
  isTankoubonId,
  ReaderRouteParams,
  ServerConfig,
  TankChapter,
  TankoubonPayload
} from '../../domain/model/LanraragiModels';
import { describeUserFacingError, isEnglishSystemLanguage, localized } from '../../common/Localization';
import { PageTopBar } from '../../common/UiComponents';
import { AppLog } from '../../data/log/AppLog';
import { BookmarkPickerSheet } from '../category/BookmarkPickerSheet';
import { TankoubonPickerSheet } from '../category/TankoubonPickerSheet';
import { ArchiveCoverView } from '../library/ArchiveCoverView';

function emptyArchive(): ArchiveItem {
  const payload: ArchiveIndexPayload = {
    arcid: '',
    extension: '',
    isnew: false,
    tags: '',
    title: '',
    pagecount: 0,
    progress: 0
  };
  return new ArchiveItem(payload);
}

interface DeleteDialogResult {
  index: number;
}

@Component
export struct ArchiveInfoPage {
  @Consume('pathStack') private pathStack: NavPathStack = new NavPathStack();
  archive: ArchiveItem = emptyArchive();
  offline: boolean = false;
  offlineServerUrl: string = '';
  onTagSelected: (tag: string) => void = (tag: string): void => {};
  onArchiveDeleted: (archiveId: string) => void = (archiveId: string): void => {};
  onLocalDownloadDeleted: (archiveId: string) => void = (archiveId: string): void => {};
  onOpenChapter?: (startPage: number) => void = undefined;
  @State private tankChapters: Array<TankChapter> = [];
  @State private tankChaptersLoading: boolean = false;
  @State private tankChaptersError: string = '';
  @State private displayArchive: ArchiveItem = emptyArchive();
  @StorageProp('lanarkLastUpdatedProgress') @Watch('onGlobalProgressUpdated')
  private lastUpdatedProgress: string = '';
  @StorageProp('lanarkCategoriesChangedToken') @Watch('onCategoriesChanged')
  private categoriesChangedToken: string = '';
  @State private staticCategories: Array<CategoryItem> = [];
  @State private memberCategoryIds: Array<string> = [];
  @State private bookmarkCategoryId: string = '';
  @State private isCategoryStateLoading: boolean = false;
  @State private togglingCategoryId: string = '';
  @State private bookmarkPickerVisible: boolean = false;
  @State private memberTankoubons: Array<TankoubonPayload> = [];
  @State private isTankStateLoading: boolean = false;
  @State private tankPickerVisible: boolean = false;
  @State private removingChapterId: string = '';
  @State private tocEntries: Array<ArchiveTocEntry> = [];
  @State private isArchiveDeleting: boolean = false;
  @State private deleteError: string = '';
  @State private downloadTask: DownloadTask | undefined = undefined;
  @State private isDownloaded: boolean = false;
  @State private coverServerUrl: string = '';
  @State private coverApiKey: string = '';
  // `isDownloaded` is only meaningful once a check has actually succeeded. A
  // failed check must not read as "not downloaded", because that is exactly what
  // decides whether deleting touches the server copy.
  @State private isDownloadStateKnown: boolean = false;
  // Bound once so the same reference can be unregistered.
  private readonly downloadListener: () => void = (): void => {
    this.onDownloadChanged();
  };

  aboutToAppear(): void {
    this.displayArchive = this.archive;
    this.tocEntries = this.archive.toc.slice();
    this.refreshDownloadState();
    this.loadCategoryAndTocState();
    this.loadTankChapters();
    this.loadTankoubonMembership();
    DownloadManager.addChangeListener(this.downloadListener);
  }

  private onCategoriesChanged(): void {
    if (!this.offline && this.archive.id.length > 0) {
      this.loadCategoryAndTocState();
    }
  }

  private onGlobalProgressUpdated(): void {
    const signal: string = this.lastUpdatedProgress;
    if (signal.length === 0 || this.archive.id.length === 0) {
      return;
    }
    const parts: Array<string> = signal.split('|');
    if (parts.length < 3 || parts[0] !== this.archive.id) {
      return;
    }
    const pageNumber: number = Number.parseInt(parts[1]);
    const pageCount: number = Number.parseInt(parts[2]);
    if (Number.isNaN(pageNumber) || pageNumber < 0) {
      return;
    }
    const base: ArchiveItem = this.displayArchive.id.length > 0 ? this.displayArchive : this.archive;
    const payload: ArchiveIndexPayload = base.toPayload();
    payload.progress = pageNumber;
    if (!Number.isNaN(pageCount) && pageCount > 0 && payload.pagecount <= 0) {
      payload.pagecount = pageCount;
    }
    this.displayArchive = new ArchiveItem(payload);
  }

  aboutToDisappear(): void {
    DownloadManager.removeChangeListener(this.downloadListener);
  }

  /**
   * Reacts to a download change instead of polling twice a second.
   *
   * The snapshot is only reassigned when it actually differs, and the on-disk
   * state is re-checked once the task stops running, because that is when the
   * manifest can have appeared. Polling here used to cost a keystore query, a
   * manifest parse and one stat per page file every 500 ms.
   */
  private onDownloadChanged(): void {
    const next: DownloadTask | undefined = DownloadManager.taskFor(this.archive.id);
    const changed: boolean = this.downloadTask === undefined || next === undefined ||
      next.status !== this.downloadTask.status ||
      next.completedPages !== this.downloadTask.completedPages;
    if (changed) {
      this.downloadTask = next;
    }
    if (!DownloadManager.isActive(this.archive.id)) {
      this.refreshDownloadState();
    }
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Bottom }) {
        Column({ space: 6 }) {
          PageTopBar({
            title: localized('档案信息'),
            backAccessibilityText: localized('返回阅读界面'),
            onBack: (): void => {
              this.pathStack.pop();
            }
          })
            .padding({ left: 16, right: 16, top: 4 })

          List({ space: 14 }) {
            ListItem() {
              this.archiveSummaryCard()
            }
            if (isTankoubonId(this.archive.id) && !this.offline) {
              ListItem() {
                this.tankChaptersSection()
              }
            }
            if (!this.offline) {
              ListItem() {
                this.categorySection()
              }
            }
            if (!this.offline && !isTankoubonId(this.archive.id)) {
              ListItem() {
                this.tankoubonMembershipSection()
              }
            }
            if (this.tocEntries.length > 0) {
              ListItem() {
                this.tocPreviewSection()
              }
            }
            ListItem() {
              this.tagSection()
            }
            ListItem() {
              this.downloadSection()
            }
            ListItem() {
              this.dangerSection()
            }
          }
          .width('100%')
          .layoutWeight(1)
          .edgeEffect(EdgeEffect.Spring)
          .scrollBar(BarState.Off)
          .padding({ left: 16, right: 16, top: 4, bottom: 32 })
        }
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: 820 })
        .backgroundColor($r('app.color.page_background'))

        if (this.bookmarkPickerVisible && !this.offline) {
          BookmarkPickerSheet({
            archiveId: this.archive.id,
            archiveTitle: this.archive.title,
            serverUrl: this.coverServerUrl,
            apiKey: this.coverApiKey,
            darkSurface: false,
            initialMemberIds: this.memberCategoryIds,
            onMembershipChanged: (memberIds: Array<string>): void => {
              this.memberCategoryIds = memberIds;
            },
            onManageCategories: (): void => {
              this.pathStack.pushPath({
                name: 'CategoryManage',
                param: new Object()
              });
            },
            onClose: (): void => {
              this.bookmarkPickerVisible = false;
            }
          })
        }

        if (this.tankPickerVisible && !this.offline && !isTankoubonId(this.archive.id)) {
          TankoubonPickerSheet({
            archiveIds: [this.archive.id],
            headerSubtitle: this.archive.title,
            serverUrl: this.coverServerUrl,
            apiKey: this.coverApiKey,
            darkSurface: false,
            onChanged: (): void => {
              this.loadTankoubonMembership();
              AppStorage.setOrCreate('lanarkTankoubonsChangedToken', `${Date.now()}`);
            },
            onClose: (): void => {
              this.tankPickerVisible = false;
            }
          })
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.page_background'))
    }
    .hideTitleBar(true)
    .backgroundColor($r('app.color.page_background'))
  }

  @Builder
  private categorySection() {
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          Image(this.isBookmarked() ?
            $r('app.media.icon_bookmark_filled') : $r('app.media.icon_bookmark'))
            .width(18)
            .height(18)
            .renderMode(ImageRenderMode.Template)
            .fillColor(this.isBookmarked() ?
              $r('app.color.tag_language_text') : $r('app.color.accent_text'))
        }
        .width(36)
        .height(36)
        .borderRadius(11)
        .backgroundColor(this.isBookmarked() ?
          $r('app.color.tag_language_bg') : $r('app.color.accent_soft'))

        Text(localized('收藏夹'))
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Button(this.isBookmarked() ?
          (this.memberCategoryIds.length > 1 ?
            `${localized('已收藏')} · ${this.memberCategoryIds.length}` : localized('已收藏')) :
          localized('选择收藏夹'))
          .height(32)
          .padding({ left: 12, right: 12 })
          .borderRadius(16)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.isBookmarked() ?
            $r('app.color.tag_language_text') : $r('app.color.accent_text'))
          .backgroundColor(this.isBookmarked() ?
            $r('app.color.tag_language_bg') : $r('app.color.accent_soft'))
          .onClick(() => {
            this.bookmarkPickerVisible = true;
          })
      }
      .width('100%')

      if (this.isCategoryStateLoading && this.staticCategories.length === 0) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color($r('app.color.accent'))
          Text(localized('加载中…'))
            .fontSize(13)
            .fontColor($r('app.color.text_tertiary'))
        }
        .width('100%')
        .padding({ top: 4, bottom: 4 })
      } else if (this.assignedCategories().length === 0) {
        Text(localized('暂未加入任何收藏夹，点击右上角选择或新建收藏夹。',
          'Not in any collection yet. Tap the button above to choose or create one.'))
          .fontSize(13)
          .lineHeight(19)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
      } else {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.assignedCategories(), (category: CategoryItem) => {
            Row({ space: 5 }) {
              Text('✓')
                .fontSize(12)
                .fontWeight(FontWeight.Bold)
                .fontColor(Color.White)
                .hitTestBehavior(HitTestMode.None)
              Text(category.name)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(Color.White)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .hitTestBehavior(HitTestMode.None)
            }
            .padding({ left: 12, right: 12, top: 7, bottom: 7 })
            .margin({ right: 8, bottom: 8 })
            .borderRadius(99)
            .backgroundColor($r('app.color.accent'))
            .onClick(() => {
              this.bookmarkPickerVisible = true;
            })
          }, (category: CategoryItem) => `arc-cat-${category.id}-${category.name}`)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  @Builder
  private tankoubonMembershipSection() {
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          Image($r('app.media.icon_category'))
            .width(18)
            .height(18)
            .renderMode(ImageRenderMode.Template)
            .fillColor($r('app.color.accent_text'))
        }
        .width(36)
        .height(36)
        .borderRadius(11)
        .backgroundColor($r('app.color.accent_soft'))

        Text(localized('单行本', 'Tankoubons'))
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        Button(this.memberTankoubons.length > 0 ?
          localized('管理单行本', 'Manage') :
          localized('加入单行本', 'Add to tankoubon'))
          .height(32)
          .padding({ left: 12, right: 12 })
          .borderRadius(16)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.accent_text'))
          .backgroundColor($r('app.color.accent_soft'))
          .onClick(() => {
            this.tankPickerVisible = true;
          })
      }
      .width('100%')

      if (this.isTankStateLoading && this.memberTankoubons.length === 0) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color($r('app.color.accent'))
          Text(localized('加载中…'))
            .fontSize(13)
            .fontColor($r('app.color.text_tertiary'))
        }
        .width('100%')
        .padding({ top: 4, bottom: 4 })
      } else if (this.memberTankoubons.length === 0) {
        Text(localized('暂未加入任何单行本，点击右上角加入或新建单行本。',
          'Not in any tankoubon yet. Tap above to add or create one.'))
          .fontSize(13)
          .lineHeight(19)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
      } else {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.memberTankoubons, (tank: TankoubonPayload) => {
            Row({ space: 5 }) {
              Text('✓')
                .fontSize(12)
                .fontWeight(FontWeight.Bold)
                .fontColor(Color.White)
                .hitTestBehavior(HitTestMode.None)
              Text(tank.name !== undefined && tank.name.length > 0 ? tank.name : tank.id)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor(Color.White)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .hitTestBehavior(HitTestMode.None)
            }
            .padding({ left: 12, right: 12, top: 7, bottom: 7 })
            .margin({ right: 8, bottom: 8 })
            .borderRadius(99)
            .backgroundColor($r('app.color.accent'))
            .onClick(() => {
              this.tankPickerVisible = true;
            })
          }, (tank: TankoubonPayload) => `arc-tank-${tank.id}-${tank.name ?? ''}`)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  @Builder
  private tankChaptersSection() {
    Column({ space: 12 }) {
      Row() {
        Text(localized('包含档案', 'Contained archives'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        Text(this.tankChaptersLoading ? localized('加载中…', 'Loading…') :
          `${this.tankChapters.length} ${localized('个', 'items')}`)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_tertiary'))
          .padding({ left: 9, right: 9, top: 3, bottom: 3 })
          .backgroundColor($r('app.color.surface_muted'))
          .borderRadius(99)
      }
      .width('100%')

      Text(localized('点击任意档案可跳到对应页，点击右侧图标可将其移出单行本。',
        'Tap any archive to jump to its pages, or tap the remove icon to take it out of this tankoubon.'))
        .copyOption(CopyOptions.LocalDevice)
        .fontSize(13)
        .lineHeight(19)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')

      if (this.tankChaptersError.length > 0) {
        Text(this.tankChaptersError)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(13)
          .fontColor($r('app.color.error'))
          .width('100%')
          .padding(10)
          .backgroundColor($r('app.color.error_soft'))
          .borderRadius(12)
      } else if (!this.tankChaptersLoading && this.tankChapters.length === 0) {
        Text(localized('没有可选择的档案'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(14)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
      } else {
        Column({ space: 8 }) {
          ForEach(this.tankChapters, (chapter: TankChapter, index: number) => {
            Row({ space: 10 }) {
              Row({ space: 12 }) {
                Text(`${index + 1}`)
                  .width(28)
                  .height(28)
                  .textAlign(TextAlign.Center)
                  .fontSize(13)
                  .fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.accent_text'))
                  .backgroundColor($r('app.color.accent_soft'))
                  .borderRadius(14)
                Column({ space: 3 }) {
                  Text(chapter.title)
                    .copyOption(CopyOptions.LocalDevice)
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(2)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                  Text(`${chapter.pageCount} ${localized('页', 'pages')} · ` +
                    `${chapter.startPage}-${chapter.endPage}`)
                    .copyOption(CopyOptions.LocalDevice)
                    .fontSize(12)
                    .fontColor($r('app.color.text_tertiary'))
                    .width('100%')
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                Image($r('app.media.icon_chevron_right'))
                  .width(18)
                  .height(18)
                  .renderMode(ImageRenderMode.Template)
                  .fillColor($r('app.color.text_tertiary'))
              }
              .layoutWeight(1)
              .alignItems(VerticalAlign.Center)
              .accessibilityText(localized('跳到该档案', 'Jump to this archive'))
              .onClick(() => {
                this.openTankChapter(chapter);
              })

              Button({ type: ButtonType.Circle }) {
                if (this.removingChapterId === chapter.archiveId) {
                  LoadingProgress()
                    .width(16)
                    .height(16)
                    .color($r('app.color.error'))
                } else {
                  Image($r('app.media.icon_trash'))
                    .width(15)
                    .height(15)
                    .renderMode(ImageRenderMode.Template)
                    .fillColor($r('app.color.error'))
                }
              }
              .width(34)
              .height(34)
              .backgroundColor($r('app.color.error_soft'))
              .enabled(this.removingChapterId.length === 0)
              .accessibilityText(localized('从单行本移出', 'Remove from tankoubon'))
              .onClick(() => {
                this.confirmRemoveChapterFromTank(chapter);
              })
            }
            .width('100%')
            .padding(12)
            .backgroundColor($r('app.color.surface_muted'))
            .borderRadius(14)
            .alignItems(VerticalAlign.Center)
          }, (chapter: TankChapter) =>
            `info-tank-chapter-${chapter.archiveId}-${chapter.startPage}-${this.removingChapterId === chapter.archiveId}`)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  private assignedCategories(): Array<CategoryItem> {
    return this.staticCategories.filter((cat: CategoryItem) => this.isInCategory(cat.id));
  }

  @Builder
  private tocPreviewSection() {
    Column({ space: 10 }) {
      Row() {
        Text(localized('章节目录'))
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        Text(`${this.tocEntries.length} ${localized('项', 'items')}`)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_tertiary'))
          .padding({ left: 9, right: 9, top: 3, bottom: 3 })
          .backgroundColor($r('app.color.surface_muted'))
          .borderRadius(99)
      }
      .width('100%')

      Column({ space: 6 }) {
        ForEach(this.tocEntries, (entry: ArchiveTocEntry) => {
          Row({ space: 10 }) {
            Text(`P.${entry.page}`)
              .fontSize(11.5)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.accent_text'))
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .backgroundColor($r('app.color.accent_soft'))
              .borderRadius(8)
              .constraintSize({ minWidth: 46 })
              .textAlign(TextAlign.Center)
            Text(entry.name)
              .fontSize(14)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 4, bottom: 4 })
        }, (entry: ArchiveTocEntry) => `info-toc-${entry.page}-${entry.name}`)
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  private isInCategory(categoryId: string): boolean {
    return this.memberCategoryIds.indexOf(categoryId) >= 0;
  }

  private isBookmarked(): boolean {
    return this.memberCategoryIds.length > 0;
  }

  private async loadCategoryAndTocState(): Promise<void> {
    if (this.offline || this.archive.id.length === 0) {
      return;
    }
    this.isCategoryStateLoading = true;
    try {
      const config: ServerConfig = await this.repository().load();
      if (config.serverUrl.length === 0) {
        return;
      }
      const client: LanraragiApiClient = new LanraragiApiClient(config.serverUrl, config.apiKey);
      const allCategories: Array<CategoryItem> = await client.fetchCategories();
      this.staticCategories = allCategories.filter((cat: CategoryItem) => cat.isStatic);
      try {
        const archiveCats: Array<CategoryItem> =
          await client.fetchArchiveCategories(this.archive.id);
        this.memberCategoryIds = archiveCats.map((cat: CategoryItem) => cat.id);
      } catch (memberError) {
        this.memberCategoryIds = this.staticCategories
          .filter((cat: CategoryItem) => cat.containsArchive(this.archive.id))
          .map((cat: CategoryItem) => cat.id);
      }
      try {
        this.bookmarkCategoryId = await client.fetchBookmarkLink();
      } catch (bookmarkError) {
        this.bookmarkCategoryId = '';
      }
      try {
        const freshMeta: ArchiveItem = await client.fetchArchiveMetadata(this.archive.id);
        this.tocEntries = freshMeta.toc;
      } catch (metaError) {
        // Keep existing ToC snapshot if metadata fetch fails.
      }
    } catch (error) {
      // Category card degrades quietly if the server is temporarily unreachable.
    } finally {
      this.isCategoryStateLoading = false;
    }
  }

  private async toggleArchiveCategory(
    category: CategoryItem,
    isBookmarkAction: boolean = false
  ): Promise<void> {
    if (this.togglingCategoryId.length > 0 || this.archive.id.length === 0) {
      return;
    }
    this.togglingCategoryId = category.id;
    try {
      const config: ServerConfig = await this.repository().load();
      if (config.serverUrl.length === 0) {
        return;
      }
      const client: LanraragiApiClient = new LanraragiApiClient(config.serverUrl, config.apiKey);
      const currentlyIn: boolean = this.isInCategory(category.id);
      if (currentlyIn) {
        await client.removeArchiveFromCategory(category.id, this.archive.id);
        this.memberCategoryIds =
          this.memberCategoryIds.filter((id: string) => id !== category.id);
        this.showInfoToast(isBookmarkAction ?
          localized('已移出收藏夹') :
          localized(`已移出分类“${category.name}”`, `Removed from "${category.name}"`));
      } else {
        await client.addArchiveToCategory(category.id, this.archive.id);
        const next: Array<string> = this.memberCategoryIds.slice();
        next.push(category.id);
        this.memberCategoryIds = next;
        this.showInfoToast(isBookmarkAction ?
          localized('已加入收藏夹') :
          localized(`已加入分类“${category.name}”`, `Added to "${category.name}"`));
      }
      AppStorage.setOrCreate('lanarkCategoriesChangedToken', `${Date.now()}`);
    } catch (error) {
      this.showInfoToast(describeUserFacingError(error, localized('操作失败，请重试')));
    } finally {
      this.togglingCategoryId = '';
    }
  }

  private showInfoToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (error) {
      // Toast availability must not interrupt archive actions.
    }
  }

  @Builder
  private downloadSection() {
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          Image($r('app.media.icon_download'))
            .width(18)
            .height(18)
            .renderMode(ImageRenderMode.Template)
            .fillColor(this.isDownloaded ? $r('app.color.success') : $r('app.color.accent_text'))
        }
        .width(36)
        .height(36)
        .borderRadius(11)
        .backgroundColor(this.isDownloaded ? $r('app.color.success_soft') : $r('app.color.accent_soft'))

        Text(localized('离线阅读'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)

        if (this.isDownloaded) {
          Text(localized('已下载'))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.success'))
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .backgroundColor($r('app.color.success_soft'))
            .borderRadius(99)
        }
      }
      .width('100%')

      Text(localized('下载到应用内后可在无网络时阅读，下载内容不会修改服务器中的原始档案。'))
        .copyOption(CopyOptions.LocalDevice)
        .fontSize(13)
        .lineHeight(19)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')

      if (this.downloadTask !== undefined &&
        (this.downloadTask.status === 'downloading' || this.downloadTask.status === 'queued')) {
        Column({ space: 6 }) {
          Progress({
            value: this.downloadTask.completedPages,
            total: Math.max(this.downloadTask.totalPages, 1),
            type: ProgressType.Linear
          })
            .width('100%')
            .height(6)
            .color($r('app.color.accent'))
            .backgroundColor($r('app.color.surface_muted'))
          Text(`${this.downloadTask.completedPages}/${this.downloadTask.totalPages} ${localized('页', 'pages')} · ${localized('下载中')}`)
            .copyOption(CopyOptions.LocalDevice)
            .fontSize(12)
            .fontColor($r('app.color.text_tertiary'))
            .width('100%')
        }
        .width('100%')
      }

      if (this.downloadTask !== undefined && this.downloadTask.status === 'failed') {
        Text(this.downloadTask.errorMessage)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(13)
          .fontColor($r('app.color.error'))
          .width('100%')
          .padding(10)
          .backgroundColor($r('app.color.error_soft'))
          .borderRadius(12)
      }

      Button(this.isDownloaded ? localized('已下载，可离线阅读') :
        (this.downloadTask !== undefined && this.downloadTask.status === 'downloading' ?
          localized('下载管理中') : localized('下载当前档案')))
        .width('100%')
        .height(46)
        .borderRadius(23)
        .enabled(!this.isDownloaded &&
          (this.downloadTask === undefined ||
            (this.downloadTask.status !== 'downloading' && this.downloadTask.status !== 'queued')))
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.isDownloaded ? $r('app.color.success') : Color.White)
        .backgroundColor(this.isDownloaded ?
          $r('app.color.success_soft') : $r('app.color.accent'))
        .onClick(() => {
          this.startDownload();
        })
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  @Builder
  private archiveSummaryCard() {
    Stack({ alignContent: Alignment.TopStart }) {
      // Soft atmospheric blurred backdrop derived from the archive cover.
      if (this.coverServerUrl.length > 0 && this.archive.id.length > 0) {
        ArchiveCoverView({
          archiveId: this.archive.id,
          fileExtension: this.archive.fileExtension,
          serverUrl: this.coverServerUrl,
          apiKey: this.coverApiKey,
          coverWidth: '100%',
          coverHeight: 168,
          coverRadius: 0,
          cropCover: true
        })
          .blur(32)
          .opacity(0.24)
          .hitTestBehavior(HitTestMode.None)
      }

      Row({ space: 16 }) {
        Stack() {
          if (this.coverServerUrl.length > 0 && this.archive.id.length > 0) {
            ArchiveCoverView({
              archiveId: this.archive.id,
              fileExtension: this.archive.fileExtension,
              serverUrl: this.coverServerUrl,
              apiKey: this.coverApiKey,
              coverWidth: 96,
              coverHeight: 136,
              coverRadius: 12,
              cropCover: true
            })
          } else {
            Column() {
              Text(this.archive.fileExtension.length > 0 ?
                this.archive.fileExtension.toUpperCase() : 'ARC')
                .fontSize(12)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.extension_text'))
            }
            .width(96)
            .height(136)
            .justifyContent(FlexAlign.Center)
            .backgroundColor($r('app.color.surface_muted'))
            .borderRadius(12)
          }
        }
        .borderRadius(12)
        .shadow({ radius: 16, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 6 })

        Column({ space: 10 }) {
          Text(this.archive.title)
            .copyOption(CopyOptions.LocalDevice)
            .fontSize(18)
            .lineHeight(24)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .maxLines(4)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Flex({ wrap: FlexWrap.Wrap }) {
            if (this.archive.fileExtension.length > 0) {
              Text(this.archive.fileExtension.toUpperCase())
                .fontSize(11)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.extension_text'))
                .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                .backgroundColor($r('app.color.surface_muted'))
                .borderRadius(8)
                .margin({ right: 6, bottom: 6 })
            }

            Text(`${this.displayArchive.pageCount} ${localized('页', 'pages')}`)
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_secondary'))
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .backgroundColor($r('app.color.surface_muted'))
              .borderRadius(8)
              .margin({ right: 6, bottom: 6 })

            if (this.isDownloaded || this.offline) {
              Text(localized('已离线'))
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.success'))
                .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                .backgroundColor($r('app.color.success_soft'))
                .borderRadius(8)
                .margin({ right: 6, bottom: 6 })
            }
          }
          .width('100%')

          Column({ space: 6 }) {
            Row() {
              Text(localized('阅读进度'))
                .fontSize(12)
                .fontColor($r('app.color.text_tertiary'))
                .layoutWeight(1)
              Text(this.displayArchive.progressText)
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.displayArchive.readingState === 2 ?
                  $r('app.color.success') : $r('app.color.accent_text'))
            }
            .width('100%')

            Stack({ alignContent: Alignment.Start }) {
              Row()
                .width('100%')
                .height(5)
                .backgroundColor($r('app.color.surface_muted'))
                .borderRadius(2.5)
              Row()
                .width(`${Math.min(this.displayArchive.progressRatio * 100, 100)}%`)
                .height(5)
                .backgroundColor(this.displayArchive.readingState === 2 ?
                  $r('app.color.success') : $r('app.color.accent'))
                .borderRadius(2.5)
            }
            .width('100%')
            .height(5)
          }
          .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding(16)
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 16, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
    .clip(true)
  }

  @Builder
  private tagSection() {
    Column({ space: 12 }) {
      Row() {
        Text(localized('全部标签'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        Text(`${this.archive.tagItems().length} ${localized('项', 'tags')}`)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_tertiary'))
          .padding({ left: 9, right: 9, top: 3, bottom: 3 })
          .backgroundColor($r('app.color.surface_muted'))
          .borderRadius(99)
      }
      .width('100%')

      if (this.archive.tagItems().length === 0) {
        Text(localized('当前档案没有标签'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(14)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .padding({ top: 8, bottom: 8 })
      } else {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(this.archive.tagItems(), (tag: string, index: number) => {
            Row({ space: 4 }) {
              if (this.tagNamespace(tag).length > 0) {
                Text(this.tagNamespace(tag))
                  .fontSize(11.5)
                  .fontColor(this.tagTextColor(tag))
                  .opacity(0.72)
                  .hitTestBehavior(HitTestMode.None)
                Text(this.tagBody(tag))
                  .fontSize(12.5)
                  .lineHeight(18)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.tagTextColor(tag))
                  .maxLines(3)
                  .hitTestBehavior(HitTestMode.None)
              } else {
                Text(tag)
                  .fontSize(12.5)
                  .lineHeight(18)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(this.tagTextColor(tag))
                  .maxLines(3)
                  .hitTestBehavior(HitTestMode.None)
              }
            }
            .constraintSize({ maxWidth: '100%' })
            .padding({ left: 11, right: 11, top: 6, bottom: 6 })
            .margin({ right: 8, bottom: 8 })
            .backgroundColor(this.tagBackgroundColor(tag))
            .borderRadius(99)
            .accessibilityText(`${localized('搜索标签', 'Search tag')} ${tag}`)
            .onClick(() => {
              this.onTagSelected(tag);
            })
          }, (tag: string, index: number) => `archive-tag-${index}-${tag}`)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  private tagNamespace(tag: string): string {
    const colon: number = tag.indexOf(':');
    if (colon <= 0) {
      return '';
    }
    return tag.substring(0, colon).trim();
  }

  private tagBody(tag: string): string {
    const colon: number = tag.indexOf(':');
    if (colon <= 0) {
      return tag;
    }
    return tag.substring(colon + 1).trim();
  }

  private tagBackgroundColor(tag: string): ResourceColor {
    const ns: string = this.tagNamespace(tag).toLowerCase();
    if (ns === 'artist') {
      return $r('app.color.tag_artist_bg');
    }
    if (ns === 'group') {
      return $r('app.color.tag_group_bg');
    }
    if (ns === 'parody' || ns === 'series') {
      return $r('app.color.tag_parody_bg');
    }
    if (ns === 'character') {
      return $r('app.color.tag_character_bg');
    }
    if (ns === 'language') {
      return $r('app.color.tag_language_bg');
    }
    return $r('app.color.accent_soft');
  }

  private tagTextColor(tag: string): ResourceColor {
    const ns: string = this.tagNamespace(tag).toLowerCase();
    if (ns === 'artist') {
      return $r('app.color.tag_artist_text');
    }
    if (ns === 'group') {
      return $r('app.color.tag_group_text');
    }
    if (ns === 'parody' || ns === 'series') {
      return $r('app.color.tag_parody_text');
    }
    if (ns === 'character') {
      return $r('app.color.tag_character_text');
    }
    if (ns === 'language') {
      return $r('app.color.tag_language_text');
    }
    return $r('app.color.accent_text');
  }

  @Builder
  private dangerSection() {
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          Image($r('app.media.icon_trash'))
            .width(18)
            .height(18)
            .renderMode(ImageRenderMode.Template)
            .fillColor($r('app.color.error'))
        }
        .width(36)
        .height(36)
        .borderRadius(11)
        .backgroundColor($r('app.color.error_soft'))

        Text(this.isDownloaded || this.offline ? localized('本地下载管理') : localized('危险操作'))
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.isDownloaded || this.offline ?
            $r('app.color.text_primary') : $r('app.color.error'))
          .layoutWeight(1)
      }
      .width('100%')

      Text(this.isDownloaded || this.offline ?
        localized('这里只删除本地离线副本，不会删除服务器档案。') :
        localized('删除会同时移除服务器中的档案文件和元数据，此操作无法撤销。'))
        .copyOption(CopyOptions.LocalDevice)
        .fontSize(13)
        .lineHeight(19)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')

      if (this.deleteError.length > 0) {
        Text(this.deleteError)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(13)
          .fontColor($r('app.color.error'))
          .width('100%')
          .padding(10)
          .backgroundColor($r('app.color.error_soft'))
          .borderRadius(12)
      }

      Button(this.isArchiveDeleting ? localized('正在删除…') :
        (this.isDownloaded || this.offline ? localized('删除本地下载') :
          (isTankoubonId(this.archive.id) ?
            localized('删除当前单行本', 'Delete this tankoubon') : localized('删除当前档案'))))
        .width('100%')
        .height(46)
        .borderRadius(23)
        .enabled(!this.isArchiveDeleting)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.error'))
        .backgroundColor($r('app.color.error_soft'))
        .onClick(() => {
          this.confirmDelete();
        })
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.error_soft') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  private async confirmDelete(): Promise<void> {
    if (this.isArchiveDeleting || this.archive.id.length === 0) {
      return;
    }
    this.deleteError = '';
    try {
      // Re-check local storage immediately before showing the destructive action.
      // This prevents a downloaded archive from falling through to server deletion
      // while the periodic download-state refresh is still running.
      await this.refreshDownloadState();
      if (DownloadManager.isActive(this.archive.id)) {
        this.deleteError = localized('该档案正在下载，请先在下载管理中清除任务');
        return;
      }
      if (!this.isDownloadStateKnown && !this.offline) {
        this.deleteError = localized('无法确认本地下载状态，请稍后重试');
        return;
      }
      const deletingTankoubon: boolean = isTankoubonId(this.archive.id);
      const result: DeleteDialogResult = await
        (this.getUIContext().getPromptAction().showDialog({
        title: this.isDownloaded || this.offline ?
          localized('确认删除本地下载？') :
          (deletingTankoubon ? localized('确认删除当前单行本？', 'Delete this tankoubon?') :
            localized('确认删除当前档案？')),
        message: this.isDownloaded || this.offline ?
          localized('只会删除手机上的离线副本，不会删除服务器档案。') :
          (deletingTankoubon ?
            localized('只会删除这个单行本分组和单行本自己的元数据，其中的档案仍然保留在服务器上。',
              'Only this tankoubon grouping and its own metadata will be deleted; the archives it contains stay on the server.') :
            (isEnglishSystemLanguage() ?
              `“${this.archive.title}” will be permanently deleted from the server. Files and metadata cannot be recovered.` :
              `“${this.archive.title}”将从服务器永久删除，文件和元数据均无法恢复。`)),
        buttons: [
          { text: localized('取消'), color: $r('app.color.text_secondary') },
          { text: localized('删除'), color: $r('app.color.error') }
        ]
      }) as Promise<DeleteDialogResult>);
      if (result.index !== 1) {
        return;
      }
      await this.deleteArchive();
    } catch (error) {
      this.deleteError = this.describeError(error);
    }
  }

  private async deleteArchive(): Promise<void> {
    this.isArchiveDeleting = true;
    this.deleteError = '';
    AppLog.warn('archive', `delete requested for ${this.archive.id} ` +
      `"${this.archive.title}" offline=${this.offline} downloaded=${this.isDownloaded}`);
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      if (this.offline && this.offlineServerUrl.length > 0) {
        // Stop the worker first: one that is mid-fetch would otherwise recreate
        // the files removed below.
        await DownloadManager.cancelAndWait(this.archive.id);
        new OfflineArchiveCache(context, this.offlineServerUrl).clearArchive(this.archive.id);
        await new OfflineProgressRepository(context).clear(this.archive.id);
        this.isDownloaded = false;
        AppLog.warn('archive', `local download of ${this.archive.id} deleted (offline path)`);
        this.onLocalDownloadDeleted(this.archive.id);
        return;
      }
      const config: ServerConfig = await this.repository().load();
      if (this.isDownloaded || this.offline) {
        const storageServerUrl: string = this.offlineServerUrl.length > 0 ?
          this.offlineServerUrl : config.serverUrl;
        await DownloadManager.cancelAndWait(this.archive.id);
        new OfflineArchiveCache(context, storageServerUrl).clearArchive(this.archive.id);
        await new OfflineProgressRepository(context).clear(this.archive.id);
        this.isDownloaded = false;
        AppLog.warn('archive',
          `local download of ${this.archive.id} deleted (server archive kept)`);
        this.onLocalDownloadDeleted(this.archive.id);
        return;
      }
      // Never fall through to deleting the server copy while the local state is
      // unknown or a download is still writing files for this archive.
      if (DownloadManager.isActive(this.archive.id) || !this.isDownloadStateKnown) {
        AppLog.warn('archive',
          `delete of ${this.archive.id} refused: active=${DownloadManager.isActive(this.archive.id)} ` +
          `stateKnown=${this.isDownloadStateKnown}`);
        this.deleteError = localized('无法确认本地下载状态，请稍后重试');
        return;
      }
      const client: LanraragiApiClient =
        new LanraragiApiClient(config.serverUrl, config.apiKey);
      await client.deleteArchive(this.archive.id);
      await DownloadManager.cancelAndWait(this.archive.id);
      new OfflineArchiveCache(context, config.serverUrl).clearArchive(this.archive.id);
      await new OfflineProgressRepository(context).clear(this.archive.id);
      AppLog.warn('archive', `server archive ${this.archive.id} deleted and local copies cleared`);
      this.onArchiveDeleted(this.archive.id);
    } catch (error) {
      AppLog.error('archive', `delete of ${this.archive.id} failed: ${AppLog.describe(error)}`);
      this.deleteError = this.describeError(error);
    } finally {
      this.isArchiveDeleting = false;
    }
  }

  private async loadTankoubonMembership(): Promise<void> {
    if (this.offline || this.archive.id.length === 0 || isTankoubonId(this.archive.id)) {
      return;
    }
    this.isTankStateLoading = true;
    try {
      const config: ServerConfig = await this.repository().load();
      if (config.serverUrl.length === 0) {
        return;
      }
      const client: LanraragiApiClient = new LanraragiApiClient(config.serverUrl, config.apiKey);
      const allTanks: Array<TankoubonPayload> = await client.fetchTankoubonRecords();
      this.memberTankoubons = allTanks.filter((tank: TankoubonPayload) => {
        const list: Array<string> = tank.archives ?? [];
        return list.indexOf(this.archive.id) >= 0;
      });
    } catch (error) {
      // Tankoubon membership card degrades quietly if the server is temporarily unreachable.
    } finally {
      this.isTankStateLoading = false;
    }
  }

  private async confirmRemoveChapterFromTank(chapter: TankChapter): Promise<void> {
    if (this.removingChapterId.length > 0 || !isTankoubonId(this.archive.id)) {
      return;
    }
    try {
      const result: DeleteDialogResult = await
        (this.getUIContext().getPromptAction().showDialog({
          title: localized('移出单行本？', 'Remove from tankoubon?'),
          message: localized(
            `将“${chapter.title}”从当前单行本中移出？原档案仍会保留在服务器中。`,
            `Remove "${chapter.title}" from this tankoubon? The archive itself will stay on the server.`
          ),
          buttons: [
            { text: localized('取消'), color: $r('app.color.text_secondary') },
            { text: localized('移出', 'Remove'), color: $r('app.color.error') }
          ]
        }) as Promise<DeleteDialogResult>);
      if (result.index !== 1) {
        return;
      }
      await this.removeChapterFromTank(chapter);
    } catch (error) {
      // Ignore dialog cancellation.
    }
  }

  private async removeChapterFromTank(chapter: TankChapter): Promise<void> {
    this.removingChapterId = chapter.archiveId;
    try {
      const config: ServerConfig = await this.repository().load();
      if (config.serverUrl.length === 0) {
        return;
      }
      const client: LanraragiApiClient = new LanraragiApiClient(config.serverUrl, config.apiKey);
      await client.removeArchiveFromTankoubon(this.archive.id, chapter.archiveId);
      this.showInfoToast(localized('已从单行本移出', 'Removed from tankoubon'));
      AppStorage.setOrCreate('lanarkTankoubonsChangedToken', `${Date.now()}`);
      await this.loadTankChapters();
    } catch (error) {
      this.showInfoToast(describeUserFacingError(error, localized('移出失败，请重试')));
    } finally {
      this.removingChapterId = '';
    }
  }

  private async loadTankChapters(): Promise<void> {
    if (!isTankoubonId(this.archive.id) || this.offline) {
      return;
    }
    this.tankChaptersLoading = true;
    this.tankChaptersError = '';
    try {
      const config: ServerConfig = await this.repository().load();
      if (config.serverUrl.length === 0) {
        throw new Error(localized('请先在设置中配置服务器'));
      }
      const client: LanraragiApiClient =
        new LanraragiApiClient(config.serverUrl, config.apiKey);
      this.tankChapters = await client.fetchTankoubonChapters(this.archive.id);
    } catch (error) {
      this.tankChapters = [];
      this.tankChaptersError = describeUserFacingError(
        error, localized('加载单行本档案失败'));
    } finally {
      this.tankChaptersLoading = false;
    }
  }

  private openTankChapter(chapter: TankChapter): void {
    if (this.onOpenChapter !== undefined) {
      this.onOpenChapter(chapter.startPage);
      return;
    }
    this.pathStack.pushPath({
      name: 'ArchiveReader',
      param: new ReaderRouteParams(
        this.archive,
        true,
        this.offline,
        this.offlineServerUrl,
        chapter.startPage
      )
    });
  }

  private repository(): ServerConfigRepository {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    return new ServerConfigRepository(context);
  }

  private async startDownload(): Promise<void> {
    if (this.archive.id.length === 0 || this.isDownloaded) {
      return;
    }
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const config: ServerConfig = await this.repository().load();
      DownloadManager.start(context, config, this.archive);
      this.downloadTask = DownloadManager.taskFor(this.archive.id);
    } catch (error) {
      this.downloadTask = new DownloadTask(
        this.archive.id,
        this.archive.title,
        this.archive.pageCount,
        0,
        'failed',
        this.describeDownloadError(error)
      );
    }
  }

  private async refreshDownloadState(): Promise<void> {
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const task: DownloadTask | undefined = DownloadManager.taskFor(this.archive.id);
      this.downloadTask = task;
      const config: ServerConfig = await this.repository().load();
      const storageServerUrl: string = this.offlineServerUrl.length > 0 ?
        this.offlineServerUrl : config.serverUrl;
      this.coverServerUrl = storageServerUrl;
      this.coverApiKey = config.apiKey;
      this.isDownloaded = storageServerUrl.length > 0 &&
        new OfflineArchiveCache(context, storageServerUrl).isDownloaded(this.archive.id);
      this.isDownloadStateKnown = storageServerUrl.length > 0;
      if (this.offline && this.displayArchive.progress <= 0 && this.archive.id.length > 0) {
        const savedOfflineProgress: number =
          await new OfflineProgressRepository(context).load(this.archive.id);
        if (savedOfflineProgress > 0 && savedOfflineProgress > this.displayArchive.progress) {
          this.displayArchive = this.displayArchive.withProgress(savedOfflineProgress);
        }
      }
    } catch (error) {
      // A failed check leaves the state unknown rather than "not downloaded".
      this.isDownloadStateKnown = false;
    }
  }

  private describeDownloadError(error: Object): string {
    if (error instanceof Error && error.message.length > 0) {
      return error.message;
    }
    return localized('下载档案失败');
  }

  private describeError(error: Object): string {
    return describeUserFacingError(error, localized('删除档案失败'));
  }
}
