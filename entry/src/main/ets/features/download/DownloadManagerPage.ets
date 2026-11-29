import { common } from '@kit.AbilityKit';
import { OfflineArchiveCache, OfflineArchiveRecord } from '../../data/cache/OfflineArchiveCache';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import { DownloadManager, DownloadTask } from '../../data/download/DownloadManager';
import { localized } from '../../common/Localization';
import { EmptyStateView, PageTopBar } from '../../common/UiComponents';

@Component
export struct DownloadManagerPage {
  @Consume('pathStack') private pathStack: NavPathStack = new NavPathStack();
  @State private tasks: Array<DownloadTask> = [];
  @State private completedCount: number = 0;
  private lastActiveCount: number = 0;
  private isCountBusy: boolean = false;
  // Bound once so the same reference can be unregistered.
  private readonly downloadListener: () => void = (): void => {
    this.onDownloadsChanged();
  };

  aboutToAppear(): void {
    this.refresh();
    DownloadManager.addChangeListener(this.downloadListener);
  }

  aboutToDisappear(): void {
    DownloadManager.removeChangeListener(this.downloadListener);
  }

  /**
   * Re-reads the task list on change instead of every 500 ms.
   *
   * `snapshot()` builds fresh objects on every call, so the assignment is
   * guarded by a value comparison; without it the whole list re-rendered twice
   * per second even when nothing had changed.
   */
  private onDownloadsChanged(): void {
    this.applySnapshot();
    const active: number = this.activeTaskCount(this.tasks);
    if (this.lastActiveCount > 0 && active === 0) {
      // A download just stopped, so the offline archive set may have changed.
      this.refreshCompletedCount();
    }
    this.lastActiveCount = active;
  }

  private applySnapshot(): void {
    const next: Array<DownloadTask> = DownloadManager.snapshot();
    if (!DownloadManager.sameTasks(next, this.tasks)) {
      this.tasks = next;
    }
  }

  private activeTaskCount(tasks: Array<DownloadTask>): number {
    let count: number = 0;
    for (let index: number = 0; index < tasks.length; index += 1) {
      if (tasks[index].status === 'queued' || tasks[index].status === 'downloading') {
        count += 1;
      }
    }
    return count;
  }

  build() {
    NavDestination() {
      Column({ space: 10 }) {
        PageTopBar({
          title: localized('下载管理'),
          subtitle: `${localized('已下载')} ${this.completedCount} ${localized('项', 'items')}`,
          backAccessibilityText: localized('返回已下载'),
          onBack: (): void => {
            this.pathStack.pop();
          }
        })
          .padding({ left: 16, right: 16, top: 4 })

        if (this.tasks.length === 0) {
          EmptyStateView({
            icon: $r('app.media.icon_download'),
            title: localized('暂无下载任务'),
            description: localized('开始下载后，这里会显示实时进度。')
          })
        } else {
          List({ space: 12 }) {
            ForEach(this.tasks, (task: DownloadTask) => {
              ListItem() {
                this.taskRow(task)
              }
            }, (task: DownloadTask) =>
              `download-task-${task.archiveId}-${task.status}-${task.completedPages}-${task.totalPages}`)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          .padding({ left: 16, right: 16, top: 2, bottom: 24 })
        }
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: 820 })
      .backgroundColor($r('app.color.page_background'))
    }
    .hideTitleBar(true)
    .backgroundColor($r('app.color.page_background'))
  }

  @Builder
  private taskRow(task: DownloadTask) {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Text(task.title)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Text(this.statusText(task))
          .fontSize(11.5)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.statusBadgeTextColor(task))
          .padding({ left: 9, right: 9, top: 3.5, bottom: 3.5 })
          .backgroundColor(this.statusBadgeBgColor(task))
          .borderRadius(99)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (task.status === 'downloading' || task.status === 'queued') {
        Progress({ value: task.completedPages, total: Math.max(task.totalPages, 1), type: ProgressType.Linear })
          .width('100%')
          .height(6)
          .color($r('app.color.accent'))
          .backgroundColor($r('app.color.surface_muted'))
        Row({ space: 10 }) {
          Text(`${task.completedPages}/${task.totalPages} ${localized('页', 'pages')}`)
            .copyOption(CopyOptions.LocalDevice)
            .fontSize(12)
            .fontColor($r('app.color.text_tertiary'))
            .layoutWeight(1)
          Text(`${Math.round(task.completedPages / Math.max(task.totalPages, 1) * 100)}%`)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.accent_text'))
          Button(localized('取消', 'Cancel'))
            .type(ButtonType.Normal)
            .height(28)
            .fontSize(12)
            .fontColor($r('app.color.error'))
            .backgroundColor($r('app.color.error_soft'))
            .borderRadius(99)
            .padding({ left: 10, right: 10 })
            .onClick(() => {
              this.cancelTask(task.archiveId);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else if (task.status === 'failed') {
        Text(task.errorMessage)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(12.5)
          .lineHeight(18)
          .fontColor($r('app.color.error'))
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .padding(10)
          .backgroundColor($r('app.color.error_soft'))
          .borderRadius(10)
        Row({ space: 10 }) {
          Blank()
          Button(localized('重试', 'Retry'))
            .type(ButtonType.Normal)
            .height(30)
            .fontSize(12)
            .fontColor($r('app.color.accent_text'))
            .backgroundColor($r('app.color.accent_soft'))
            .borderRadius(99)
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              this.retryTask(task.archiveId);
            })
          Button(localized('移除', 'Remove'))
            .type(ButtonType.Normal)
            .height(30)
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .backgroundColor($r('app.color.surface_muted'))
            .borderRadius(99)
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              DownloadManager.forget(task.archiveId);
            })
        }
        .width('100%')
      } else {
        Row({ space: 10 }) {
          Text(`${task.totalPages} ${localized('页', 'pages')} · ${localized('下载完成')}`)
            .copyOption(CopyOptions.LocalDevice)
            .fontSize(12)
            .fontColor($r('app.color.success'))
            .layoutWeight(1)
          Button(localized('清除', 'Clear'))
            .type(ButtonType.Normal)
            .height(28)
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .backgroundColor($r('app.color.surface_muted'))
            .borderRadius(99)
            .padding({ left: 10, right: 10 })
            .onClick(() => {
              DownloadManager.forget(task.archiveId);
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding(15)
    .backgroundColor($r('app.color.surface'))
    .borderRadius(16)
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
  }

  private statusBadgeTextColor(task: DownloadTask): ResourceColor {
    if (task.status === 'failed') {
      return $r('app.color.error');
    }
    if (task.status === 'completed') {
      return $r('app.color.success');
    }
    if (task.status === 'queued') {
      return $r('app.color.warning');
    }
    return $r('app.color.accent_text');
  }

  private statusBadgeBgColor(task: DownloadTask): ResourceColor {
    if (task.status === 'failed') {
      return $r('app.color.error_soft');
    }
    if (task.status === 'completed') {
      return $r('app.color.success_soft');
    }
    if (task.status === 'queued') {
      return $r('app.color.warning_soft');
    }
    return $r('app.color.accent_soft');
  }

  private statusText(task: DownloadTask): string {
    if (task.status === 'queued') {
      return localized('排队中');
    }
    if (task.status === 'downloading') {
      return localized('下载中');
    }
    if (task.status === 'completed') {
      return localized('已完成');
    }
    return localized('下载失败');
  }

  private cancelTask(archiveId: string): void {
    DownloadManager.cancelAndWait(archiveId).catch(() => {});
  }

  private retryTask(archiveId: string): void {
    const context: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    DownloadManager.retry(context, archiveId);
  }

  private async refresh(): Promise<void> {
    this.applySnapshot();
    this.lastActiveCount = this.activeTaskCount(this.tasks);
    await this.refreshCompletedCount();
  }

  /** Walks every offline manifest, so it only runs on appear and on completion. */
  private async refreshCompletedCount(): Promise<void> {
    if (this.isCountBusy) {
      return;
    }
    this.isCountBusy = true;
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const config = await new ServerConfigRepository(context).load();
      const records: Array<OfflineArchiveRecord> =
        new OfflineArchiveCache(context, config.serverUrl).listRecords();
      this.completedCount = records.length;
    } catch (error) {
      this.completedCount = 0;
    } finally {
      this.isCountBusy = false;
    }
  }
}
