import { common } from '@kit.AbilityKit';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import { CategoryItem, ServerConfig } from '../../domain/model/LanraragiModels';
import { describeUserFacingError, localized } from '../../common/Localization';

@Component
export struct BookmarkPickerSheet {
  archiveId: string = '';
  archiveTitle: string = '';
  serverUrl: string = '';
  apiKey: string = '';
  darkSurface: boolean = false;
  initialMemberIds: Array<string> = [];
  onMembershipChanged: (memberIds: Array<string>) => void = (memberIds: Array<string>): void => {};
  onManageCategories: () => void = (): void => {};
  onClose: () => void = (): void => {};

  @State private staticCategories: Array<CategoryItem> = [];
  @State private memberIds: Array<string> = [];
  @State private defaultBookmarkId: string = '';
  @State private isLoading: boolean = false;
  @State private togglingId: string = '';
  @State private newFolderName: string = '';
  @State private isCreating: boolean = false;
  @State private errorMessage: string = '';
  private resolvedServerUrl: string = '';
  private resolvedApiKey: string = '';
  private destroyed: boolean = false;

  aboutToAppear(): void {
    this.memberIds = this.initialMemberIds.slice();
    this.loadFolders();
  }

  aboutToDisappear(): void {
    this.destroyed = true;
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#7A000000')
        .onClick(() => {
          if (!this.isCreating) {
            this.onClose();
          }
        })

      Column({ space: 14 }) {
        // Sheet drag handle.
        Row()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor(this.darkSurface ? '#4DFFFFFF' : $r('app.color.divider'))
          .alignSelf(ItemAlign.Center)

        // Header row.
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(localized('选择收藏夹'))
              .fontSize(18)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.darkSurface ? Color.White : $r('app.color.text_primary'))
            if (this.archiveTitle.length > 0) {
              Text(this.archiveTitle)
                .fontSize(12)
                .fontColor(this.darkSurface ? '#99FFFFFF' : $r('app.color.text_tertiary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)

          Button(localized('管理'))
            .height(32)
            .padding({ left: 12, right: 12 })
            .borderRadius(16)
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.darkSurface ? '#D9FFFFFF' : $r('app.color.text_secondary'))
            .backgroundColor(this.darkSurface ? '#24FFFFFF' : $r('app.color.surface_muted'))
            .onClick(() => {
              this.onClose();
              this.onManageCategories();
            })

          Button({ type: ButtonType.Circle }) {
            Text('×')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.darkSurface ? Color.White : $r('app.color.text_primary'))
          }
          .width(34)
          .height(34)
          .backgroundColor(this.darkSurface ? '#24FFFFFF' : $r('app.color.surface_muted'))
          .accessibilityText(localized('取消'))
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

        // Folder list.
        if (this.isLoading && this.staticCategories.length === 0) {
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
        } else if (this.staticCategories.length === 0) {
          Column({ space: 8 }) {
            Image($r('app.media.icon_bookmark'))
              .width(30)
              .height(30)
              .renderMode(ImageRenderMode.Template)
              .fillColor(this.darkSurface ? '#66FFFFFF' : $r('app.color.text_tertiary'))
            Text(localized('还没有收藏夹，在下方输入名称即可新建并收藏。'))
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
            ForEach(this.sortedFolders(), (category: CategoryItem) => {
              ListItem() {
                this.folderRow(category)
              }
            }, (category: CategoryItem) =>
              `bm-pick-${category.id}-${category.name}-${category.archiveIds.length}-${this.isSelected(category.id)}-${this.togglingId === category.id}`)
          }
          .width('100%')
          .constraintSize({ minHeight: 120, maxHeight: 320 })
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
        }

        // Inline "Create new folder and bookmark" bar.
        Column({ space: 8 }) {
          Divider()
            .color(this.darkSurface ? '#1FFFFFFF' : $r('app.color.divider'))

          Row({ space: 8 }) {
            TextInput({
              placeholder: localized('新建收藏夹名称'),
              text: this.newFolderName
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
                this.newFolderName = value;
              })

            Button(this.isCreating ? localized('处理中…') : localized('新建并收藏'))
              .height(42)
              .padding({ left: 14, right: 14 })
              .borderRadius(21)
              .fontSize(13.5)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor(this.darkSurface ? '#FF4C8DFF' : $r('app.color.accent'))
              .enabled(!this.isCreating && this.togglingId.length === 0 &&
                this.newFolderName.trim().length > 0)
              .onClick(() => {
                this.createAndAddFolder();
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
    .zIndex(30)
  }

  @Builder
  private folderRow(category: CategoryItem) {
    Row({ space: 12 }) {
      // Selection indicator circle.
      Stack({ alignContent: Alignment.Center }) {
        if (this.togglingId === category.id) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color(this.isSelected(category.id) ? Color.White : '#FF4C8DFF')
        } else if (this.isSelected(category.id)) {
          Text('✓')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(Color.White)
        }
      }
      .width(24)
      .height(24)
      .borderRadius(12)
      .backgroundColor(this.isSelected(category.id) ?
        '#FF4C8DFF' : (this.darkSurface ? '#1FFFFFFF' : $r('app.color.surface_muted')))
      .border({
        width: this.isSelected(category.id) ? 0 : 1,
        color: this.darkSurface ? '#40FFFFFF' : $r('app.color.card_border')
      })

      Row({ space: 6 }) {
        Text(category.name)
          .fontSize(15)
          .fontWeight(this.isSelected(category.id) ? FontWeight.Bold : FontWeight.Medium)
          .fontColor(this.darkSurface ? Color.White : $r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '75%' })

        if (category.id === this.defaultBookmarkId) {
          Text(localized('默认'))
            .fontSize(10.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.darkSurface ? '#FFFFC44D' : $r('app.color.tag_language_text'))
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor(this.darkSurface ? '#2EFFC44D' : $r('app.color.tag_language_bg'))
            .borderRadius(99)
        }
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)

      Text(`${this.displayArchiveCount(category)} ${localized('本', 'items')}`)
        .fontSize(12)
        .fontColor(this.darkSurface ? '#99FFFFFF' : $r('app.color.text_tertiary'))
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .borderRadius(14)
    .backgroundColor(this.isSelected(category.id) ?
      (this.darkSurface ? '#2B4C8DFF' : $r('app.color.accent_soft')) :
      (this.darkSurface ? '#16FFFFFF' : $r('app.color.surface_muted')))
    .border({
      width: 0.5,
      color: this.isSelected(category.id) ?
        (this.darkSurface ? '#554C8DFF' : $r('app.color.accent')) :
        (this.darkSurface ? '#1FFFFFFF' : $r('app.color.card_border'))
    })
    .opacity(this.togglingId === category.id ? 0.72 : 1)
    .onClick(() => {
      this.toggleFolder(category);
    })
  }

  private isSelected(categoryId: string): boolean {
    return this.memberIds.indexOf(categoryId) >= 0;
  }

  private displayArchiveCount(category: CategoryItem): number {
    const serverHad: boolean = category.containsArchive(this.archiveId);
    const localHas: boolean = this.isSelected(category.id);
    if (serverHad === localHas) {
      return category.archiveIds.length;
    }
    return Math.max(category.archiveIds.length + (localHas ? 1 : -1), 0);
  }

  private sortedFolders(): Array<CategoryItem> {
    const copy: Array<CategoryItem> = this.staticCategories.slice();
    copy.sort((left: CategoryItem, right: CategoryItem) => {
      const leftSelected: number = this.isSelected(left.id) ? 1 : 0;
      const rightSelected: number = this.isSelected(right.id) ? 1 : 0;
      if (leftSelected !== rightSelected) {
        return rightSelected - leftSelected;
      }
      const leftDefault: number = left.id === this.defaultBookmarkId ? 1 : 0;
      const rightDefault: number = right.id === this.defaultBookmarkId ? 1 : 0;
      if (leftDefault !== rightDefault) {
        return rightDefault - leftDefault;
      }
      if (left.pinned !== right.pinned) {
        return right.pinned ? 1 : -1;
      }
      return left.name.localeCompare(right.name);
    });
    return copy;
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

  private async loadFolders(): Promise<void> {
    if (this.isLoading || this.archiveId.length === 0) {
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
      const all: Array<CategoryItem> = await client.fetchCategories();
      if (this.destroyed) {
        return;
      }
      this.staticCategories = all.filter((cat: CategoryItem) => cat.isStatic);
      try {
        const archiveCats: Array<CategoryItem> =
          await client.fetchArchiveCategories(this.archiveId);
        if (!this.destroyed) {
          this.memberIds = archiveCats.map((cat: CategoryItem) => cat.id);
          this.onMembershipChanged(this.memberIds.slice());
        }
      } catch (memberError) {
        if (!this.destroyed) {
          this.memberIds = this.staticCategories
            .filter((cat: CategoryItem) => cat.containsArchive(this.archiveId))
            .map((cat: CategoryItem) => cat.id);
          this.onMembershipChanged(this.memberIds.slice());
        }
      }
      try {
        const bookmarkId: string = await client.fetchBookmarkLink();
        if (!this.destroyed) {
          this.defaultBookmarkId = bookmarkId;
        }
      } catch (bookmarkError) {
        // Optional metadata.
      }
    } catch (error) {
      if (!this.destroyed) {
        this.errorMessage = describeUserFacingError(error, localized('操作失败，请重试'));
      }
    } finally {
      if (!this.destroyed) {
        this.isLoading = false;
      }
    }
  }

  private async toggleFolder(category: CategoryItem): Promise<void> {
    if (this.togglingId.length > 0 || this.isCreating || this.archiveId.length === 0) {
      return;
    }
    this.togglingId = category.id;
    this.errorMessage = '';
    try {
      const client: LanraragiApiClient | undefined = await this.resolveClient();
      if (client === undefined) {
        return;
      }
      const currentlyIn: boolean = this.isSelected(category.id);
      if (currentlyIn) {
        await client.removeArchiveFromCategory(category.id, this.archiveId);
        this.memberIds = this.memberIds.filter((id: string) => id !== category.id);
        this.showToast(localized(`已移出“${category.name}”`, `Removed from "${category.name}"`));
      } else {
        await client.addArchiveToCategory(category.id, this.archiveId);
        const next: Array<string> = this.memberIds.slice();
        next.push(category.id);
        this.memberIds = next;
        this.showToast(localized(`已加入“${category.name}”`, `Added to "${category.name}"`));
      }
      this.onMembershipChanged(this.memberIds.slice());
      AppStorage.setOrCreate('lanarkCategoriesChangedToken', `${Date.now()}`);
    } catch (error) {
      this.errorMessage = describeUserFacingError(error, localized('操作失败，请重试'));
    } finally {
      this.togglingId = '';
    }
  }

  private async createAndAddFolder(): Promise<void> {
    const trimmedName: string = this.newFolderName.trim();
    if (this.isCreating || this.togglingId.length > 0 || trimmedName.length === 0 ||
      this.archiveId.length === 0) {
      return;
    }
    this.isCreating = true;
    this.errorMessage = '';
    try {
      const client: LanraragiApiClient | undefined = await this.resolveClient();
      if (client === undefined) {
        return;
      }
      const createdId: string = await client.createCategory(trimmedName, '', false);
      if (createdId.length > 0) {
        await client.addArchiveToCategory(createdId, this.archiveId);
        const nextMembers: Array<string> = this.memberIds.slice();
        if (nextMembers.indexOf(createdId) < 0) {
          nextMembers.push(createdId);
        }
        this.memberIds = nextMembers;
        this.onMembershipChanged(this.memberIds.slice());
      }
      this.newFolderName = '';
      AppStorage.setOrCreate('lanarkCategoriesChangedToken', `${Date.now()}`);
      this.showToast(localized(`已新建并收藏到“${trimmedName}”`,
        `Created "${trimmedName}" and saved`));
      await this.loadFolders();
    } catch (error) {
      this.errorMessage = describeUserFacingError(error, localized('操作失败，请重试'));
    } finally {
      this.isCreating = false;
    }
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (error) {
      // Toast availability must not interrupt bookmarking.
    }
  }
}
