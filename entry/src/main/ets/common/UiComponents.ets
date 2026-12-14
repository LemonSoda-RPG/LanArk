import { localized } from './Localization';

/**
 * Unified HarmonyOS NEXT navigation header for secondary pages.
 *
 * Keeps the back affordance, title typography, spacing and elevation identical
 * across every destination screen instead of mixing system title bars and
 * ad-hoc rows. Reactive fields use `@Prop` so async subtitles and toggleable
 * trailing actions always stay in sync with parent `@State`.
 */
@Component
export struct PageTopBar {
  @Prop title: string = '';
  @Prop subtitle: string = '';
  backAccessibilityText: string = '';
  onBack: () => void = (): void => {};
  @Prop actionLabel: string = '';
  @Prop actionActive: boolean = false;
  @Prop actionEnabled: boolean = true;
  actionIcon: Resource | undefined = undefined;
  actionAccessibilityText: string = '';
  onAction: () => void = (): void => {};

  build() {
    Row({ space: 12 }) {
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
      .accessibilityText(this.backAccessibilityText.length > 0 ?
        this.backAccessibilityText : localized('返回', 'Back'))
      .onClick(() => {
        this.onBack();
      })

      Column({ space: 1 }) {
        Text(this.title)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        if (this.subtitle.length > 0) {
          Text(this.subtitle)
            .copyOption(CopyOptions.LocalDevice)
            .fontSize(12)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.actionLabel.length > 0) {
        Button() {
          Row({ space: 6 }) {
            if (this.actionIcon !== undefined) {
              Image(this.actionIcon)
                .width(15)
                .height(15)
                .renderMode(ImageRenderMode.Template)
                .fillColor(this.actionActive ? Color.White : $r('app.color.accent_text'))
            }
            Text(this.actionLabel)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.actionActive ? Color.White : $r('app.color.accent_text'))
              .maxLines(1)
              .hitTestBehavior(HitTestMode.None)
          }
        }
        .height(36)
        .padding({ left: 14, right: 14 })
        .borderRadius(18)
        .enabled(this.actionEnabled)
        .backgroundColor(this.actionActive ?
          $r('app.color.accent') : $r('app.color.accent_soft'))
        .accessibilityText(this.actionAccessibilityText.length > 0 ?
          this.actionAccessibilityText : this.actionLabel)
        .onClick(() => {
          this.onAction();
        })
      }
    }
    .width('100%')
    .height(54)
    .alignItems(VerticalAlign.Center)
  }
}

/**
 * Centered empty, error, or onboarding placeholder with a soft tinted icon
 * container and an optional primary pill action.
 */
@Component
export struct EmptyStateView {
  icon: Resource = $r('app.media.icon_info');
  @Prop title: string = '';
  @Prop description: string = '';
  @Prop isError: boolean = false;
  @Prop actionLabel: string = '';
  onAction: () => void = (): void => {};
  @Prop secondaryActionLabel: string = '';
  onSecondaryAction: () => void = (): void => {};

  build() {
    Column({ space: 14 }) {
      Stack({ alignContent: Alignment.Center }) {
        Image(this.icon)
          .width(30)
          .height(30)
          .renderMode(ImageRenderMode.Template)
          .fillColor(this.isError ? $r('app.color.error') : $r('app.color.accent_text'))
      }
      .width(68)
      .height(68)
      .borderRadius(22)
      .backgroundColor(this.isError ? $r('app.color.error_soft') : $r('app.color.accent_soft'))

      Column({ space: 6 }) {
        Text(this.title)
          .copyOption(CopyOptions.LocalDevice)
          .fontSize(17)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .textAlign(TextAlign.Center)
          .width('100%')

        if (this.description.length > 0) {
          Text(this.description)
            .copyOption(CopyOptions.LocalDevice)
            .fontSize(13)
            .lineHeight(20)
            .fontColor($r('app.color.text_secondary'))
            .textAlign(TextAlign.Center)
            .width('100%')
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 320 })

      if (this.actionLabel.length > 0 || this.secondaryActionLabel.length > 0) {
        Row({ space: 10 }) {
          if (this.actionLabel.length > 0) {
            Button(this.actionLabel)
              .height(42)
              .padding({ left: 22, right: 22 })
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.accent'))
              .borderRadius(21)
              .onClick(() => {
                this.onAction();
              })
          }
          if (this.secondaryActionLabel.length > 0) {
            Button(this.secondaryActionLabel)
              .height(42)
              .padding({ left: 18, right: 18 })
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.accent_text'))
              .backgroundColor($r('app.color.accent_soft'))
              .borderRadius(21)
              .onClick(() => {
                this.onSecondaryAction();
              })
          }
        }
        .margin({ top: 4 })
      }
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .padding(28)
  }
}

/**
 * HarmonyOS-style segmented capsule selector for 2 to 4 mutually exclusive
 * options. Replaces heavy Select dropdowns for short option sets.
 */
@Component
export struct SegmentedSelector {
  options: Array<string> = [];
  @Prop selectedIndex: number = 0;
  darkSurface: boolean = false;
  onSelect: (index: number) => void = (index: number): void => {};

  build() {
    Row({ space: 4 }) {
      ForEach(this.options, (label: string, index: number) => {
        Row() {
          Text(label)
            .fontSize(13)
            .fontWeight(this.selectedIndex === index ? FontWeight.Medium : FontWeight.Regular)
            .fontColor(this.optionTextColor(index))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .hitTestBehavior(HitTestMode.None)
        }
        .layoutWeight(1)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .padding({ left: 8, right: 8 })
        .borderRadius(10)
        .backgroundColor(this.optionBackgroundColor(index))
        .shadow(this.selectedIndex === index && !this.darkSurface ?
          { radius: 8, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 2 } :
          { radius: 0, color: Color.Transparent, offsetX: 0, offsetY: 0 })
        .animation({ duration: 180, curve: Curve.EaseOut })
        .accessibilityText(label)
        .accessibilityChecked(this.selectedIndex === index)
        .onClick(() => {
          if (this.selectedIndex !== index) {
            this.onSelect(index);
          }
        })
      }, (label: string, index: number) => `seg-${index}-${label}`)
    }
    .width('100%')
    .padding(4)
    .borderRadius(14)
    .backgroundColor(this.darkSurface ? '#26FFFFFF' : $r('app.color.segment_track'))
  }

  private optionTextColor(index: number): ResourceColor {
    if (this.darkSurface) {
      return this.selectedIndex === index ? Color.White : '#B8FFFFFF';
    }
    return this.selectedIndex === index ? $r('app.color.accent_text') : $r('app.color.text_secondary');
  }

  private optionBackgroundColor(index: number): ResourceColor {
    if (this.darkSurface) {
      return this.selectedIndex === index ? '#FF4C8DFF' : Color.Transparent;
    }
    return this.selectedIndex === index ? $r('app.color.segment_thumb') : Color.Transparent;
  }
}

/**
 * Compact wrap-able pill selector for 5-6 discrete settings values such as grid
 * column counts or preload page counts.
 */
@Component
export struct OptionChipsSelector {
  options: Array<string> = [];
  @Prop selectedIndex: number = 0;
  darkSurface: boolean = false;
  onSelect: (index: number) => void = (index: number): void => {};

  build() {
    Flex({ wrap: FlexWrap.Wrap }) {
      ForEach(this.options, (label: string, index: number) => {
        Row() {
          Text(label)
            .fontSize(13)
            .fontWeight(this.selectedIndex === index ? FontWeight.Medium : FontWeight.Regular)
            .fontColor(this.chipTextColor(index))
            .maxLines(1)
            .hitTestBehavior(HitTestMode.None)
        }
        .height(34)
        .padding({ left: 14, right: 14 })
        .margin({ right: 8, bottom: 8 })
        .borderRadius(17)
        .backgroundColor(this.chipBackgroundColor(index))
        .animation({ duration: 160, curve: Curve.EaseOut })
        .accessibilityText(label)
        .accessibilityChecked(this.selectedIndex === index)
        .onClick(() => {
          if (this.selectedIndex !== index) {
            this.onSelect(index);
          }
        })
      }, (label: string, index: number) => `chip-${index}-${label}`)
    }
    .width('100%')
  }

  private chipTextColor(index: number): ResourceColor {
    if (this.darkSurface) {
      return this.selectedIndex === index ? Color.White : '#B8FFFFFF';
    }
    return this.selectedIndex === index ? Color.White : $r('app.color.text_secondary');
  }

  private chipBackgroundColor(index: number): ResourceColor {
    if (this.darkSurface) {
      return this.selectedIndex === index ? '#FF4C8DFF' : '#26FFFFFF';
    }
    return this.selectedIndex === index ? $r('app.color.accent') : $r('app.color.surface_muted');
  }
}
