import { ArchiveItem } from '../../domain/model/LanraragiModels';
import { localized } from '../../common/Localization';
import { ArchiveCoverView } from './ArchiveCoverView';

/**
 * The "NEW" or completed status flag on a cover.
 *
 * Reads the archive through `@ObjectLink` so clearing the flag while the card is
 * on screen redraws it.
 */
@Component
export struct ArchiveNewBadge {
  @ObjectLink archive: ArchiveItem;
  marginTop: number = 0;
  marginRight: number = 0;

  build() {
    if (this.archive.displayAsNew) {
      Text('NEW')
        .fontSize(10)
        .fontWeight(FontWeight.Bold)
        .fontColor(Color.White)
        .padding({ left: 7, right: 7, top: 3, bottom: 3 })
        .backgroundColor($r('app.color.new_badge'))
        .borderRadius(99)
        .shadow({ radius: 6, color: '#40000000', offsetX: 0, offsetY: 2 })
        .margin({ top: this.marginTop, right: this.marginRight })
        .hitTestBehavior(HitTestMode.None)
    } else if (this.archive.readingState === 2) {
      Row({ space: 2 }) {
        Text('✓')
          .fontSize(10)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
          .hitTestBehavior(HitTestMode.None)
      }
      .padding({ left: 6, right: 6, top: 3, bottom: 3 })
      .backgroundColor('#CC168A47')
      .borderRadius(99)
      .margin({ top: this.marginTop, right: this.marginRight })
      .hitTestBehavior(HitTestMode.None)
    }
  }
}

/** Page position under a cover: unread, in progress, or finished. */
@Component
export struct ArchiveProgressText {
  @ObjectLink archive: ArchiveItem;
  fontSize: number = 11;

  build() {
    Row({ space: 6 }) {
      Text(`${this.archive.pageCount} ${localized('页', 'pages')}`)
        .fontSize(this.fontSize)
        .fontColor($r('app.color.text_tertiary'))
        .hitTestBehavior(HitTestMode.None)

      Text('·')
        .fontSize(this.fontSize)
        .fontColor($r('app.color.text_tertiary'))
        .hitTestBehavior(HitTestMode.None)

      Text(this.archive.progressText)
        .fontSize(this.fontSize)
        .fontWeight(this.archive.readingState === 1 ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.statusTextColor())
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .hitTestBehavior(HitTestMode.None)
    }
    .width('100%')
    .hitTestBehavior(HitTestMode.None)
  }

  private statusTextColor(): ResourceColor {
    if (this.archive.readingState === 1) {
      return $r('app.color.accent_text');
    }
    if (this.archive.readingState === 2) {
      return $r('app.color.success');
    }
    return $r('app.color.text_tertiary');
  }
}

/** Slim reading progress bar layered along the bottom edge of a cover. */
@Component
export struct ArchiveCoverProgressBar {
  @ObjectLink archive: ArchiveItem;

  build() {
    if (this.archive.progress > 0 && this.archive.pageCount > 0) {
      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(3)
          .backgroundColor('#4DFFFFFF')
        Row()
          .width(`${Math.min(this.archive.progressRatio * 100, 100)}%`)
          .height(3)
          .backgroundColor(this.archive.readingState === 2 ?
            $r('app.color.success') : $r('app.color.accent'))
      }
      .width('100%')
      .height(3)
      .hitTestBehavior(HitTestMode.None)
    }
  }
}

/**
 * Selection ring and top-left check badge rendered over a cover card while
 * library batch-selection mode is active. Observes AppStorage directly so
 * toggling selection never recreates the surrounding LazyForEach cover tile.
 */
@Component
export struct ArchiveSelectionCoverOverlay {
  archiveId: string = '';
  @StorageProp('lanarkSelectionMode') private selectionMode: boolean = false;
  @StorageProp('lanarkSelectedIds') private selectedIds: Array<string> = [];

  private isSelected(): boolean {
    return this.archiveId.length > 0 && this.selectedIds.indexOf(this.archiveId) >= 0;
  }

  build() {
    if (this.selectionMode) {
      Stack({ alignContent: Alignment.TopStart }) {
        // Subtle tint + crisp accent ring when selected.
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(this.isSelected() ? '#334C8DFF' : '#26000000')
          .border({
            width: this.isSelected() ? 2.5 : 0,
            color: $r('app.color.accent')
          })

        Stack({ alignContent: Alignment.Center }) {
          if (this.isSelected()) {
            Text('✓')
              .fontSize(13)
              .fontWeight(FontWeight.Bold)
              .fontColor(Color.White)
          }
        }
        .width(24)
        .height(24)
        .margin({ left: 8, top: 8 })
        .borderRadius(12)
        .backgroundColor(this.isSelected() ? $r('app.color.accent') : '#99121720')
        .border({
          width: this.isSelected() ? 0 : 1.5,
          color: '#E6FFFFFF'
        })
        .shadow({ radius: 6, color: '#55000000', offsetX: 0, offsetY: 2 })
      }
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.None)
    }
  }
}

/** Leading circular checkbox used on list-view rows during batch selection. */
@Component
export struct ArchiveSelectionCheckCircle {
  archiveId: string = '';
  @StorageProp('lanarkSelectionMode') private selectionMode: boolean = false;
  @StorageProp('lanarkSelectedIds') private selectedIds: Array<string> = [];

  private isSelected(): boolean {
    return this.archiveId.length > 0 && this.selectedIds.indexOf(this.archiveId) >= 0;
  }

  build() {
    if (this.selectionMode) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.isSelected()) {
          Text('✓')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
        }
      }
      .width(24)
      .height(24)
      .borderRadius(12)
      .backgroundColor(this.isSelected() ? $r('app.color.accent') : $r('app.color.surface_muted'))
      .border({
        width: this.isSelected() ? 0 : 1.5,
        color: $r('app.color.card_border')
      })
      .hitTestBehavior(HitTestMode.None)
    }
  }
}

/**
 * One archive as a full-bleed HarmonyOS NEXT cover card.
 *
 * Shared across the library, random and history grids so every screen presents
 * identical cover proportions, badges, progress bars and elevation.
 *
 * Presentation only: the tap is handled by the wrapping GridItem, so there is
 * one click target per card rather than a nested pair.
 */
@Component
export struct ArchiveGridCard {
  @ObjectLink archive: ArchiveItem;
  @Prop coverCrop: boolean = true;
  serverUrl: string = '';
  apiKey: string = '';
  /** Optional highlight badge shown in the top-left of the cover (e.g. history read time). */
  @Prop badgeLabel: string = '';
  /** Enables rendering the batch-selection overlay when library multi-select is active. */
  selectable: boolean = false;

  build() {
    Column({ space: 0 }) {
      Stack({ alignContent: Alignment.BottomStart }) {
        ArchiveCoverView({
          archiveId: this.archive.id,
          fileExtension: this.archive.fileExtension,
          serverUrl: this.serverUrl,
          apiKey: this.apiKey,
          coverWidth: '100%',
          coverHeight: '100%',
          coverRadius: 0,
          cropCover: this.coverCrop
        })

        // Bottom scrim keeps the page pill and progress bar legible over bright artwork.
        Row()
          .width('100%')
          .height(48)
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: [['#00000000', 0.0], ['#8A000000', 1.0]]
          })
          .hitTestBehavior(HitTestMode.None)

        // Top badges row (optional left pill + NEW/completed right badge).
        Row() {
          if (this.badgeLabel.length > 0) {
            Text(this.badgeLabel)
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .padding({ left: 7, right: 7, top: 3, bottom: 3 })
              .backgroundColor('#A60B0E14')
              .borderRadius(99)
              .maxLines(1)
              .hitTestBehavior(HitTestMode.None)
          }
          Blank()
          ArchiveNewBadge({ archive: this.archive })
        }
        .width('100%')
        .padding({ left: 8, right: 8, top: 8 })
        .position({ x: 0, y: 0 })
        .hitTestBehavior(HitTestMode.None)

        // Bottom-left compact page / progress pill + bottom edge progress bar.
        Column({ space: 6 }) {
          Row() {
            Text(this.coverPillText())
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor('#F2FFFFFF')
              .padding({ left: 7, right: 7, top: 2.5, bottom: 2.5 })
              .backgroundColor('#990B0E14')
              .borderRadius(8)
              .hitTestBehavior(HitTestMode.None)
          }
          .padding({ left: 8, right: 8 })
          .hitTestBehavior(HitTestMode.None)

          ArchiveCoverProgressBar({ archive: this.archive })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ bottom: this.archive.progress > 0 && this.archive.pageCount > 0 ? 0 : 7 })
        .hitTestBehavior(HitTestMode.None)

        if (this.selectable) {
          ArchiveSelectionCoverOverlay({ archiveId: this.archive.id })
        }
      }
      .width('100%')
      // A fixed portrait ratio keeps every card uniform regardless of column width.
      .aspectRatio(0.72)
      .clip(true)

      Column({ space: 5 }) {
        Text(this.archive.title)
          .fontSize(13.5)
          .lineHeight(18)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .constraintSize({ minHeight: 36 })
          .hitTestBehavior(HitTestMode.None)

        ArchiveProgressText({ archive: this.archive, fontSize: 11 })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 9, bottom: 10 })
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .backgroundColor($r('app.color.surface'))
    .borderRadius(16)
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .clip(true)
  }

  private coverPillText(): string {
    if (this.archive.pageCount <= 0) {
      return this.archive.fileExtension.length > 0 ?
        this.archive.fileExtension.toUpperCase() : '-';
    }
    if (this.archive.readingState === 1) {
      return `${this.archive.progress}/${this.archive.pageCount}`;
    }
    return `${this.archive.pageCount}P`;
  }
}
