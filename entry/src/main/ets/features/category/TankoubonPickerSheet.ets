import { common } from '@kit.AbilityKit';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import {
  isTankoubonId,
  ServerConfig,
  TankoubonPayload
} from '../../domain/model/LanraragiModels';
import { describeUserFacingError, localized } from '../../common/Localization';

/**
 * Bottom sheet for adding/removing one archive (toggle mode) or adding multiple
 * selected archives (batch mode) to existing or newly created Tankoubons.
 */
@Component
export struct TankoubonPickerSheet {
  /** Archive IDs to manage (1 item = toggle add/remove; >1 items = batch add). */
  archiveIds: Array<string> = [];
  headerSubtitle: string = '';
  serverUrl: string = '';
  apiKey: string = '';
  darkSurface: boolean = false;
  onChanged: () => void = (): void => {};
  onClose: () => void = (): void => {};

  @State private tankoubons: Array<TankoubonPayload> = [];
  @State private isLoading: boolean = false;
  @State private busyTankId: string = '';
  @State private newTankName: string = '';
  @State private isCreating: boolean = false;
  @State private errorMessage: string = '';
  private resolvedServerUrl: string = '';
  private resolvedApiKey: string = '';
  private destroyed: boolean = false;

  aboutToAppear(): void {
    this.loadTankoubons();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
  }

  private isSingleMode(): boolean {
    return this.validArchiveIds().length === 1;
  }

  private validArchiveIds(): Array<string> {
    return this.archiveIds.filter((id: string) => id.length > 0 && !isTankoubonId(id));
  }

  private containsSingleArchive(tank: TankoubonPayload): boolean {
    const ids: Array<string> = this.validArchiveIds();
    if (ids.length !== 1) {
      return false;
    }
    const list: Array<string> = tank.archives ?? [];
    return list.indexOf(ids[0]) >= 0;
  }

  private tankDisplayName(tank: TankoubonPayload): string {
    return tank.name !== undefined && tank.name.length > 0 ? tank.name : tank.id;
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#7A000000')
        .onClick(() => {
          if (!this.isCreating && this.busyTankId.length === 0) {
            this.onClose();
          }
        })

      Column({ space: 14 }) {
        Row()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor(this.darkSurface ? '#4DFFFFFF' : $r('app.color.divider'))
          .alignSelf(ItemAlign.Center)

        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(this.isSingleMode() ?
              localized('管理所属单行本', 'Manage Tankoubons') :
              localized(`将 ${this.validArchiveIds().length} 个档案加入单行本`,
                `Add ${this.validArchiveIds().length} archives to Tankoubon`))
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.darkSurface ? Color.White : $r('app.color.text_primary'))
            if (this.headerSubtitle.length > 0) {
              Text(this.headerSubtitle)
                .fontSize(12)
                .fontColor(this.darkSurface ? '#99FFFFFF' : $r('app.color.text_tertiary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Button({ type: ButtonType.Circle }) {
            Text('×')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.darkSurface ? Color.White : $r('app.color.text_primary'))
          }
          .width(34)
          .height(34)
          .backgroundColor(this.darkSurface ? '#24FFFFFF' : $r('app.color.surface_muted'))
          .accessibilityText(localized('关闭', 'Close'))
          .onClick(() => {
            this.onClose();
          })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.errorMessage.length > 0) {
          Text(this.errorMessage)
            .fontSize(12.5)
            .fontColor(this.darkSurface ? '#FFFF8A95' : $r('app.color.error'))
            .width('100%')
            .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            .backgroundColor(this.darkSurface ? '#2EFF4557' : $r('app.color.error_soft'))
            .borderRadius(12)
        }

        if (this.isLoading && this.tankoubons.length === 0) {
          Column({ space: 10 }) {
            LoadingProgress()
              .width(28)
              .height(28)
              .color(this.darkSurface ? '#FF4C8DFF' : $r('app.color.accent'))
            Text(localized('加载中…'))
              .fontSize(13)
              .fontColor(this.darkSurface ? '#99FFFFFF' : $r('app.color.text_tertiary'))
          }
          .width('100%')
          .height(180)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        } else if (this.tankoubons.length === 0) {
          Column({ space: 8 }) {
            Image($r('app.media.icon_category'))
              .width(30)
              .height(30)
              .renderMode(ImageRenderMode.Template)
              .fillColor(this.darkSurface ? '#66FFFFFF' : $r('app.color.text_tertiary'))
            Text(localized('还没有单行本，在下方输入名称即可新建并加入。'))
              .fontSize(13.5)
              .lineHeight(20)
              .fontColor(this.darkSurface ? '#B8FFFFFF' : $r('app.color.text_secondary'))
              .textAlign(TextAlign.Center)
              .padding({ left: 16, right: 16 })
          }
          .width('100%')
          .height(160)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        } else {
          List({ space: 8 }) {
            ForEach(this.tankoubons, (tank: TankoubonPayload) => {
              ListItem() {
                this.tankRow(tank)
              }
            }, (tank: TankoubonPayload) =>
              `tank-pick-${tank.id}-${(tank.archives ?? []).length}-${this.containsSingleArchive(tank)}-${this.busyTankId === tank.id}`)
          }
          .width('100%')
          .constraintSize({ minHeight: 120, maxHeight: 320 })
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
        }

        Column({ space: 8 }) {
          Divider()
            .color(this.darkSurface ? '#1FFFFFFF' : $r('app.color.divider'))

          Row({ space: 8 }) {
            TextInput({
              placeholder: localized('新建单行本名称', 'New tankoubon name'),
              text: this.newTankName
            })
              .height(42)
              .fontSize(14)
              .fontColor(this.darkSurface ? Color.White : $r('app.color.text_primary'))
              .placeholderColor(this.darkSurface ? '#73FFFFFF' : $r('app.color.text_tertiary'))
              .backgroundColor(this.darkSurface ? '#1FFFFFFF' : $r('app.color.surface_muted'))
              .borderRadius(12)
              .padding({ left: 12, right: 12 })
              .layoutWeight(1)
              .onChange((value: string) => {
                this.newTankName = value;
              })

            Button(this.isCreating ? localized('处理中…') : localized('新建并加入', 'Create & add'))
              .height(42)
              .padding({ left: 14, right: 14 })
              .borderRadius(21)
              .fontSize(13.5)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor(this.darkSurface ? '#FF4C8DFF' : $r('app.color.accent'))
              .enabled(!this.isCreating && this.busyTankId.length === 0 &&
                this.newTankName.trim().length > 0 && this.validArchiveIds().length > 0)
              .onClick(() => {
                this.createAndAddTankoubon();
              })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxWidth: 580 })
      .padding({ left: 18, right: 18, top: 10, bottom: 24 })
      .backgroundColor(this.darkSurface ? '#F0141A24' : $r('app.color.surface'))
      .backgroundBlurStyle(this.darkSurface ? BlurStyle.COMPONENT_ULTRA_THICK : BlurStyle.NONE)
      .borderRadius({ topLeft: 28, topRight: 28 })
      .border({
        width: 0.5,
        color: this.darkSurface ? '#2EFFFFFF' : $r('app.color.card_border')
      })
      .shadow({
        radius: 32,
        color: this.darkSurface ? '#B3000000' : $r('app.color.card_shadow'),
        offsetX: 0,
        offsetY: -6
      })
      .transition(TransitionEffect.OPACITY.animation({ duration: 200, curve: Curve.EaseOut }))
    }
    .width('100%')
    .height('100%')
    .position({ x: 0, y: 0 })
    .zIndex(32)
  }

  @Builder
  private tankRow(tank: TankoubonPayload) {
    Row({ space: 12 }) {
      Stack({ alignContent: Alignment.Center }) {
        if (this.busyTankId === tank.id) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color(this.containsSingleArchive(tank) ? Color.White : '#FF4C8DFF')
        } else if (this.containsSingleArchive(tank)) {
          Text('✓')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
        } else if (!this.isSingleMode()) {
          Text('+')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.accent_text'))
        }
      }
      .width(24)
      .height(24)
      .borderRadius(12)
      .backgroundColor(this.containsSingleArchive(tank) ?
        '#FF4C8DFF' : (this.darkSurface ? '#1FFFFFFF' : $r('app.color.surface_muted')))
      .border({
        width: this.containsSingleArchive(tank) ? 0 : 1,
        color: this.darkSurface ? '#40FFFFFF' : $r('app.color.card_border')
      })

      Text(this.tankDisplayName(tank))
        .fontSize(15)
        .fontWeight(this.containsSingleArchive(tank) ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(this.darkSurface ? Color.White : $r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      Text(`${(tank.archives ?? []).length} ${localized('卷', 'items')}`)
        .fontSize(12)
        .fontColor(this.darkSurface ? '#99FFFFFF' : $r('app.color.text_tertiary'))
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .borderRadius(14)
    .backgroundColor(this.containsSingleArchive(tank) ?
      (this.darkSurface ? '#2B4C8DFF' : $r('app.color.accent_soft')) :
      (this.darkSurface ? '#16FFFFFF' : $r('app.color.surface_muted')))
    .border({
      width: 0.5,
      color: this.containsSingleArchive(tank) ?
        (this.darkSurface ? '#554C8DFF' : $r('app.color.accent')) :
        (this.darkSurface ? '#1FFFFFFF' : $r('app.color.card_border'))
    })
    .opacity(this.busyTankId === tank.id ? 0.72 : 1)
    .onClick(() => {
      this.handleTankTap(tank);
    })
  }

  private async resolveClient(): Promise<LanraragiApiClient | undefined> {
    if (this.resolvedServerUrl.length === 0) {
      if (this.serverUrl.length > 0) {
        this.resolvedServerUrl = this.serverUrl;
        this.resolvedApiKey = this.apiKey;
      } else {
        const context: common.UIAbilityContext =
          this.getUIContext().getHostContext() as common.UIAbilityContext;
        const config: ServerConfig = await new ServerConfigRepository(context).load();
        this.resolvedServerUrl = config.serverUrl;
        this.resolvedApiKey = config.apiKey;
      }
    }
    if (this.resolvedServerUrl.length === 0) {
      return undefined;
    }
    return new LanraragiApiClient(this.resolvedServerUrl, this.resolvedApiKey);
  }

  private async loadTankoubons(): Promise<void> {
    if (this.isLoading) {
      return;
    }
    this.isLoading = true;
    this.errorMessage = '';
    try {
      const client: LanraragiApiClient | undefined = await this.resolveClient();
      if (client === undefined || this.destroyed) {
        this.errorMessage = localized('请先在设置中配置服务器');
        return;
      }
      const list: Array<TankoubonPayload> = await client.fetchTankoubonRecords();
      if (!this.destroyed) {
        this.tankoubons = list;
      }
    } catch (error) {
      if (!this.destroyed) {
        this.errorMessage = describeUserFacingError(error, localized('加载单行本失败'));
      }
    } finally {
      if (!this.destroyed) {
        this.isLoading = false;
      }
    }
  }

  private async handleTankTap(tank: TankoubonPayload): Promise<void> {
    const ids: Array<string> = this.validArchiveIds();
    if (this.busyTankId.length > 0 || this.isCreating || ids.length === 0) {
      return;
    }
    this.busyTankId = tank.id;
    this.errorMessage = '';
    try {
      const client: LanraragiApiClient | undefined = await this.resolveClient();
      if (client === undefined) {
        return;
      }
      const name: string = this.tankDisplayName(tank);
      if (ids.length === 1) {
        const arcId: string = ids[0];
        if (this.containsSingleArchive(tank)) {
          await client.removeArchiveFromTankoubon(tank.id, arcId);
          this.showToast(localized(`已移出单行本“${name}”`, `Removed from "${name}"`));
        } else {
          await client.addArchiveToTankoubon(tank.id, arcId);
          this.showToast(localized(`已加入单行本“${name}”`, `Added to "${name}"`));
        }
        await this.loadTankoubons();
        this.onChanged();
      } else {
        let added: number = 0;
        const existing: Array<string> = tank.archives ?? [];
        for (let i: number = 0; i < ids.length; i += 1) {
          if (existing.indexOf(ids[i]) < 0) {
            await client.addArchiveToTankoubon(tank.id, ids[i]);
            added += 1;
          }
        }
        this.showToast(localized(`已将 ${added} 个档案加入“${name}”`,
          `Added ${added} archive(s) to "${name}"`));
        this.onChanged();
        this.onClose();
      }
    } catch (error) {
      this.errorMessage = describeUserFacingError(error, localized('操作失败，请重试'));
    } finally {
      this.busyTankId = '';
    }
  }

  private async createAndAddTankoubon(): Promise<void> {
    const trimmedName: string = this.newTankName.trim();
    const ids: Array<string> = this.validArchiveIds();
    if (this.isCreating || this.busyTankId.length > 0 || trimmedName.length === 0 || ids.length === 0) {
      return;
    }
    this.isCreating = true;
    this.errorMessage = '';
    try {
      const client: LanraragiApiClient | undefined = await this.resolveClient();
      if (client === undefined) {
        return;
      }
      const createdId: string = await client.createTankoubon(trimmedName);
      if (createdId.length > 0) {
        for (let i: number = 0; i < ids.length; i += 1) {
          await client.addArchiveToTankoubon(createdId, ids[i]);
        }
      }
      this.newTankName = '';
      this.showToast(localized(`已新建单行本“${trimmedName}”并加入`,
        `Created "${trimmedName}" and added`));
      this.onChanged();
      if (ids.length > 1) {
        this.onClose();
      } else {
        await this.loadTankoubons();
      }
    } catch (error) {
      this.errorMessage = describeUserFacingError(error, localized('创建单行本失败'));
    } finally {
      this.isCreating = false;
    }
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (error) {
      // Ignore toast failure.
    }
  }
}
