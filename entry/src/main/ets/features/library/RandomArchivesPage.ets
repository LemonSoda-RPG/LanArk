import { common } from '@kit.AbilityKit';
import {
  LibrarySettings,
  LibrarySettingsRepository
} from '../../data/config/LibrarySettingsRepository';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import {
  ArchiveItem,
  ReaderRouteParams,
  ServerConfig
} from '../../domain/model/LanraragiModels';
import { localized } from '../../common/Localization';
import { gridColumnsForWidth } from '../../common/GridColumns';
import { EmptyStateView, PageTopBar } from '../../common/UiComponents';
import { AppLog } from '../../data/log/AppLog';
import { ArchiveGridCard } from './ArchiveGridCard';

/**
 * A fresh random sample of the library, redrawn on demand.
 *
 * Picked by the server out of the whole search result rather than out of a
 * loaded page, so it can surface an archive the library grid has never scrolled
 * to. Meant for the "what should I read" case, which is why drawing again is the
 * primary action.
 */
@Component
export struct RandomArchivesPage {
  @Consume('pathStack') private pathStack: NavPathStack = new NavPathStack();
  @State private archives: Array<ArchiveItem> = [];
  @State private isLoading: boolean = false;
  @State private loadError: string = '';
  @State private coverCrop: boolean = true;
  private serverUrl: string = '';
  private apiKey: string = '';
  // How many to draw each time. Twenty fills a screen or two on a phone without
  // making the draw itself slow.
  private drawCount: number = 20;
  // 0 means "work it out from the width", the same way the library grid does;
  // a value set in the library settings overrides it. A hard-coded count made
  // this screen show fewer, larger covers than the library on the same device.
  @State private gridColumns: number = 0;
  @State private contentWidth: number = 0;
  @StorageProp('lanarkLastUpdatedProgress') @Watch('onGlobalProgressUpdated')
  private lastUpdatedProgress: string = '';

  aboutToAppear(): void {
    // The column count comes from the grid's own measured width, which is what
    // the library grid uses, so both screens land on the same count. That width
    // arrives with the first layout; until then the two-column fallback applies,
    // exactly as it does in the library.
    this.load();
  }

  private onGlobalProgressUpdated(): void {
    const signal: string = this.lastUpdatedProgress;
    if (signal.length === 0 || this.archives.length === 0) {
      return;
    }
    const parts: Array<string> = signal.split('|');
    if (parts.length < 2) {
      return;
    }
    const archiveId: string = parts[0];
    const pageNumber: number = Number.parseInt(parts[1]);
    if (archiveId.length === 0 || Number.isNaN(pageNumber) || pageNumber < 0) {
      return;
    }
    const index: number = this.archives.findIndex((item: ArchiveItem) => item.id === archiveId);
    if (index < 0 || this.archives[index].progress === pageNumber) {
      return;
    }
    const next: Array<ArchiveItem> = this.archives.slice();
    next[index] = next[index].withProgress(pageNumber);
    this.archives = next;
  }

  /**
   * Records the grid width, in vp.
   *
   * Area.width from onAreaChange is already in vp. Converting it again divided
   * it by the screen density (2.375 here), which dropped the estimate to a
   * single column and pinned the grid at the two-column fallback.
   */
  private updateContentWidthVp(widthVp: number): void {
    if (widthVp > 0 && Math.abs(widthVp - this.contentWidth) > 0.5) {
      this.contentWidth = widthVp;
    }
  }

  private async load(): Promise<void> {
    if (this.isLoading) {
      return;
    }
    this.isLoading = true;
    this.loadError = '';
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const config: ServerConfig = await new ServerConfigRepository(context).load();
      this.serverUrl = config.serverUrl;
      this.apiKey = config.apiKey;
      const settings: LibrarySettings = await new LibrarySettingsRepository(context).load();
      this.coverCrop = settings.coverCrop;
      this.gridColumns = settings.gridColumns;

      if (this.serverUrl.length === 0) {
        this.loadError = localized('请先在设置中配置服务器');
        return;
      }
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      this.archives = await client.fetchRandomArchives(this.drawCount, '', '');
      AppLog.info('random', `drew ${this.archives.length} archives`);
    } catch (error) {
      this.loadError = localized('随机档案加载失败');
      AppLog.error('random', `draw failed: ${AppLog.describe(error)}`);
    } finally {
      this.isLoading = false;
    }
  }

  /**
   * Tapping a card starts reading it, as tapping a card in the library does.
   *
   * The archive information page is reached from inside the reader, so opening
   * it directly here would put a step between the tap and the pages.
   */
  private openArchive(archive: ArchiveItem): void {
    this.pathStack.pushPath({
      name: 'ArchiveReader',
      param: new ReaderRouteParams(archive, false)
    });
  }

  build() {
    NavDestination() {
      Column({ space: 10 }) {
        PageTopBar({
          title: localized('随机档案'),
          subtitle: this.archives.length > 0 ?
            `${this.archives.length} ${localized('本', 'archives')}` : '',
          backAccessibilityText: localized('返回档案库'),
          onBack: (): void => {
            this.pathStack.pop();
          },
          actionLabel: localized('换一批'),
          actionIcon: $r('app.media.icon_refresh'),
          actionEnabled: !this.isLoading,
          actionAccessibilityText: localized('换一批'),
          onAction: (): void => {
            this.load();
          }
        })

        if (this.loadError.length > 0 && this.archives.length === 0) {
          EmptyStateView({
            icon: $r('app.media.icon_random'),
            title: localized('随机档案加载失败'),
            description: this.loadError,
            isError: true,
            actionLabel: localized('重试'),
            onAction: (): void => {
              this.load();
            }
          })
        } else if (this.isLoading && this.archives.length === 0) {
          Column({ space: 14 }) {
            LoadingProgress()
              .width(34)
              .height(34)
              .color($r('app.color.accent'))
            Text(localized('正在抽取…'))
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          Grid() {
            ForEach(this.archives, (archive: ArchiveItem) => {
              GridItem() {
                ArchiveGridCard({
                  archive: archive,
                  coverCrop: this.coverCrop,
                  serverUrl: this.serverUrl,
                  apiKey: this.apiKey
                })
              }
              .onClick(() => {
                this.openArchive(archive);
              })
            }, (archive: ArchiveItem) => `${archive.id}-${archive.progress}-${archive.title}`)
          }
          .columnsTemplate(this.gridTemplate())
          .columnsGap(12)
          .rowsGap(12)
          .width('100%')
          .layoutWeight(1)
          .padding({ top: 2, bottom: 24 })
          .edgeEffect(EdgeEffect.Spring)
          .scrollBar(BarState.Off)
          .onAreaChange((oldValue: Area, newValue: Area) => {
            // Already in vp, and the horizontal padding now sits on the container
            // above, as it does in the library, so this is the width the columns
            // are actually laid out in.
            if (typeof newValue.width === 'number' && newValue.width > 0) {
              this.updateContentWidthVp(newValue.width);
              AppLog.info('random',
                `grid ${newValue.width}vp, columns=${this.effectiveGridColumns()}`);
            }
          })
        }
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: 1400 })
      .padding({ left: 16, right: 16, top: 4 })
      .backgroundColor($r('app.color.page_background'))
    }
    .hideTitleBar(true)
    .backgroundColor($r('app.color.page_background'))
  }

  /**
   * Columns to show, matching the library grid.
   *
   * A count set in the library settings wins; otherwise it is derived from the
   * width with the same minimum card width and gap the library uses, so a card
   * here is the same size as a card there.
   */
  private effectiveGridColumns(): number {
    if (this.gridColumns > 0) {
      return this.gridColumns;
    }
    return gridColumnsForWidth(this.contentWidth, 160, 12);
  }

  private gridTemplate(): string {
    const columns: number = this.effectiveGridColumns();
    return `${'1fr '.repeat(columns)}`.trim();
  }
}
