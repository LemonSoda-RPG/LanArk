import { common } from '@kit.AbilityKit';
import { ServerConfigRepository } from '../../data/config/ServerConfigRepository';
import { LanraragiApiClient } from '../../data/network/LanraragiApiClient';
import { CategoryItem, ServerConfig } from '../../domain/model/LanraragiModels';
import { describeUserFacingError, localized } from '../../common/Localization';
import { EmptyStateView, PageTopBar, SegmentedSelector } from '../../common/UiComponents';

interface ConfirmDialogResult {
  index: number;
}

@Component
export struct CategoryManagePage {
  @Consume('pathStack') private pathStack: NavPathStack = new NavPathStack();
  @State private categories: Array<CategoryItem> = [];
  @State private bookmarkCategoryId: string = '';
  @State private isLoading: boolean = false;
  @State private isSaving: boolean = false;
  @State private busyCategoryId: string = '';
  @State private errorMessage: string = '';
  @State private editorVisible: boolean = false;
  @State private editingCategoryId: string = '';
  @State private editingHasArchives: boolean = false;
  @State private editorName: string = '';
  @State private editorTypeIndex: number = 0; // 0 = static, 1 = dynamic
  @State private editorSearch: string = '';
  @State private editorPinned: boolean = false;
  @State private editorError: string = '';
  private serverUrl: string = '';
  private apiKey: string = '';

  aboutToAppear(): void {
    this.loadData();
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Bottom }) {
        Column({ space: 10 }) {
          PageTopBar({
            title: localized('分类与收藏夹'),
            subtitle: this.categories.length > 0 ?
              `${this.categories.length} ${localized('项', 'items')}` : '',
            backAccessibilityText: localized('返回'),
            onBack: (): void => {
              this.pathStack.pop();
            },
            actionLabel: `+ ${localized('新建')}`,
            actionActive: true,
            actionEnabled: !this.isLoading && !this.isSaving,
            actionAccessibilityText: localized('新建分类'),
            onAction: (): void => {
              this.openCreateEditor();
            }
          })
            .padding({ left: 16, right: 16, top: 4 })

          if (this.isLoading && this.categories.length === 0) {
            Column({ space: 12 }) {
              LoadingProgress()
                .width(34)
                .height(34)
                .color($r('app.color.accent'))
              Text(localized('加载中…'))
                .fontSize(13.5)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
          } else if (this.errorMessage.length > 0 && this.categories.length === 0) {
            EmptyStateView({
              icon: $r('app.media.icon_category'),
              title: localized('分类列表'),
              description: this.errorMessage,
              isError: true,
              actionLabel: localized('重试'),
              onAction: (): void => {
                this.loadData();
              }
            })
          } else {
            List({ space: 12 }) {
              if (this.categories.length === 0) {
                ListItem() {
                  Column({ space: 10 }) {
                    Text(localized('还没有任何分类'))
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_primary'))
                    Text(localized('点击右上角新建静态分类或动态搜索分类。'))
                      .fontSize(13)
                      .fontColor($r('app.color.text_tertiary'))
                      .textAlign(TextAlign.Center)
                  }
                  .width('100%')
                  .padding({ top: 36, bottom: 36, left: 20, right: 20 })
                  .backgroundColor($r('app.color.surface'))
                  .border({ width: 0.5, color: $r('app.color.card_border') })
                  .borderRadius(20)
                }
              } else {
                ForEach(this.sortedCategories(), (category: CategoryItem) => {
                  ListItem() {
                    this.categoryCard(category)
                  }
                }, (category: CategoryItem) =>
                  `${category.id}-${category.name}-${category.search}-${category.pinned}-${category.archiveIds.length}-${this.bookmarkCategoryId === category.id}`)
              }
            }
            .width('100%')
            .layoutWeight(1)
            .edgeEffect(EdgeEffect.Spring)
            .scrollBar(BarState.Off)
            .padding({ left: 16, right: 16, top: 2, bottom: 32 })
          }
        }
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: 820 })
        .backgroundColor($r('app.color.page_background'))

        if (this.editorVisible) {
          this.categoryEditorOverlay()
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
  private bookmarkSummaryCard() {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Stack({ alignContent: Alignment.Center }) {
          Image(this.bookmarkCategoryId.length > 0 ?
            $r('app.media.icon_bookmark_filled') : $r('app.media.icon_bookmark'))
            .width(18)
            .height(18)
            .renderMode(ImageRenderMode.Template)
            .fillColor(this.bookmarkCategoryId.length > 0 ?
              $r('app.color.tag_language_text') : $r('app.color.accent_text'))
        }
        .width(36)
        .height(36)
        .borderRadius(11)
        .backgroundColor(this.bookmarkCategoryId.length > 0 ?
          $r('app.color.tag_language_bg') : $r('app.color.accent_soft'))

        Column({ space: 2 }) {
          Text(localized('当前收藏夹'))
            .fontSize(12)
            .fontColor($r('app.color.text_tertiary'))
          Text(this.linkedBookmarkName())
            .fontSize(15.5)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        if (this.bookmarkCategoryId.length > 0) {
          Button(localized('取消收藏夹'))
            .height(32)
            .padding({ left: 12, right: 12 })
            .borderRadius(16)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_secondary'))
            .backgroundColor($r('app.color.surface_muted'))
            .enabled(!this.isSaving)
            .onClick(() => {
              this.unlinkBookmark();
            })
        }
      }
      .width('100%')

      Text(localized('绑定一个静态分类后，可在阅读器和档案信息页一键收藏漫画。'))
        .fontSize(12.5)
        .lineHeight(18)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.surface'))
    .border({ width: 0.5, color: $r('app.color.card_border') })
    .shadow({ radius: 14, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: 4 })
    .borderRadius(20)
  }

  @Builder
  private categoryCard(category: CategoryItem) {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text(category.name)
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        if (this.bookmarkCategoryId === category.id) {
          Text(localized('收藏夹'))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.tag_language_text'))
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .backgroundColor($r('app.color.tag_language_bg'))
            .borderRadius(99)
        }

        if (category.pinned) {
          Text(localized('已置顶'))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.accent_text'))
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .backgroundColor($r('app.color.accent_soft'))
            .borderRadius(99)
        }

        Text(category.isStatic ?
          `${localized('静态')} · ${category.archiveIds.length}` :
          localized('动态'))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_secondary'))
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .backgroundColor($r('app.color.surface_muted'))
          .borderRadius(99)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (!category.isStatic) {
        Text(category.search)
          .fontSize(12.5)
          .fontColor($r('app.color.text_tertiary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }

      Row({ space: 8 }) {
        if (category.isStatic) {
          Button(this.bookmarkCategoryId === category.id ?
            localized('取消收藏夹') : localized('设为收藏夹'))
            .height(34)
            .padding({ left: 12, right: 12 })
            .borderRadius(17)
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.bookmarkCategoryId === category.id ?
              $r('app.color.tag_language_text') : $r('app.color.accent_text'))
            .backgroundColor(this.bookmarkCategoryId === category.id ?
              $r('app.color.tag_language_bg') : $r('app.color.accent_soft'))
            .enabled(this.busyCategoryId.length === 0 && !this.isSaving)
            .onClick(() => {
              if (this.bookmarkCategoryId === category.id) {
                this.unlinkBookmark();
              } else {
                this.linkBookmark(category.id);
              }
            })
        }

        Blank()

        Button(localized('编辑'))
          .height(34)
          .padding({ left: 14, right: 14 })
          .borderRadius(17)
          .fontSize(12.5)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .backgroundColor($r('app.color.surface_muted'))
          .enabled(this.busyCategoryId.length === 0 && !this.isSaving)
          .onClick(() => {
            this.openEditEditor(category);
          })

        Button(localized('删除'))
          .height(34)
          .padding({ left: 14, right: 14 })
          .borderRadius(17)
          .fontSize(12.5)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.error'))
          .backgroundColor($r('app.color.error_soft'))
          .enabled(this.busyCategoryId.length === 0 && !this.isSaving)
          .onClick(() => {
            this.confirmDeleteCategory(category);
          })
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

  @Builder
  private categoryEditorOverlay() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#66000000')
        .onClick(() => {
          if (!this.isSaving) {
            this.editorVisible = false;
          }
        })

      Column({ space: 16 }) {
        Row()
          .width(36)
          .height(4)
          .borderRadius(2)
          .backgroundColor($r('app.color.divider'))
          .alignSelf(ItemAlign.Center)

        Row() {
          Text(this.editingCategoryId.length > 0 ?
            localized('编辑分类') : localized('新建分类'))
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Button({ type: ButtonType.Circle }) {
            Text('×')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
          }
          .width(34)
          .height(34)
          .backgroundColor($r('app.color.surface_muted'))
          .enabled(!this.isSaving)
          .onClick(() => {
            this.editorVisible = false;
          })
        }
        .width('100%')

        Column({ space: 8 }) {
          Text(localized('分类名称'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')

          TextInput({
            placeholder: localized('请输入分类名称'),
            text: this.editorName
          })
            .height(44)
            .fontSize(15)
            .fontColor($r('app.color.text_primary'))
            .placeholderColor($r('app.color.text_tertiary'))
            .backgroundColor($r('app.color.surface_muted'))
            .borderRadius(12)
            .padding({ left: 14, right: 14 })
            .onChange((value: string) => {
              this.editorName = value;
            })
        }
        .width('100%')

        Column({ space: 8 }) {
          SegmentedSelector({
            options: [localized('静态分类'), localized('动态分类')],
            selectedIndex: this.editorTypeIndex,
            onSelect: (index: number): void => {
              if (index === 1 && this.editingHasArchives) {
                this.editorError = localized('已有档案的静态分类不能改为动态搜索规则。');
                return;
              }
              this.editorError = '';
              this.editorTypeIndex = index;
              if (index === 0) {
                this.editorSearch = '';
              }
            }
          })

          Text(localized('静态分类包含手动加入的档案；动态分类根据搜索条件自动匹配。'))
            .fontSize(12)
            .lineHeight(17)
            .fontColor($r('app.color.text_tertiary'))
            .width('100%')
        }
        .width('100%')

        if (this.editorTypeIndex === 1) {
          Column({ space: 8 }) {
            Text(localized('搜索条件（标签或标题关键词）'))
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')

            TextInput({
              placeholder: localized('输入搜索规则（如：language:chinese）'),
              text: this.editorSearch
            })
              .height(44)
              .fontSize(14.5)
              .fontColor($r('app.color.text_primary'))
              .placeholderColor($r('app.color.text_tertiary'))
              .backgroundColor($r('app.color.surface_muted'))
              .borderRadius(12)
              .padding({ left: 14, right: 14 })
              .onChange((value: string) => {
                this.editorSearch = value;
              })
          }
          .width('100%')
        }

        Row() {
          Text(localized('置顶显示'))
            .fontSize(14.5)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: this.editorPinned })
            .selectedColor($r('app.color.accent'))
            .onChange((isOn: boolean) => {
              this.editorPinned = isOn;
            })
        }
        .width('100%')
        .padding({ top: 2, bottom: 2 })

        if (this.editorError.length > 0) {
          Text(this.editorError)
            .fontSize(12.5)
            .fontColor($r('app.color.error'))
            .width('100%')
            .padding(10)
            .backgroundColor($r('app.color.error_soft'))
            .borderRadius(12)
        }

        Button(this.isSaving ? localized('处理中…') : localized('保存'))
          .width('100%')
          .height(46)
          .borderRadius(23)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.accent'))
          .enabled(!this.isSaving)
          .onClick(() => {
            this.saveEditor();
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: 560 })
      .padding({ left: 20, right: 20, top: 12, bottom: 28 })
      .backgroundColor($r('app.color.surface'))
      .borderRadius({ topLeft: 28, topRight: 28 })
      .border({ width: 0.5, color: $r('app.color.card_border') })
      .shadow({ radius: 30, color: $r('app.color.card_shadow'), offsetX: 0, offsetY: -6 })
    }
    .width('100%')
    .height('100%')
  }

  private linkedBookmarkName(): string {
    if (this.bookmarkCategoryId.length === 0) {
      return localized('尚未绑定收藏夹');
    }
    for (let index: number = 0; index < this.categories.length; index += 1) {
      if (this.categories[index].id === this.bookmarkCategoryId) {
        return this.categories[index].name;
      }
    }
    return this.bookmarkCategoryId;
  }

  private sortedCategories(): Array<CategoryItem> {
    const copy: Array<CategoryItem> = this.categories.slice();
    copy.sort((left: CategoryItem, right: CategoryItem) => {
      const leftBookmark: number = left.id === this.bookmarkCategoryId ? 1 : 0;
      const rightBookmark: number = right.id === this.bookmarkCategoryId ? 1 : 0;
      if (leftBookmark !== rightBookmark) {
        return rightBookmark - leftBookmark;
      }
      if (left.pinned !== right.pinned) {
        return right.pinned ? 1 : -1;
      }
      return left.name.localeCompare(right.name);
    });
    return copy;
  }

  private openCreateEditor(): void {
    this.editingCategoryId = '';
    this.editingHasArchives = false;
    this.editorName = '';
    this.editorTypeIndex = 0;
    this.editorSearch = '';
    this.editorPinned = false;
    this.editorError = '';
    this.editorVisible = true;
  }

  private openEditEditor(category: CategoryItem): void {
    this.editingCategoryId = category.id;
    this.editingHasArchives = category.isStatic && category.archiveIds.length > 0;
    this.editorName = category.name;
    this.editorTypeIndex = category.isStatic ? 0 : 1;
    this.editorSearch = category.search;
    this.editorPinned = category.pinned;
    this.editorError = '';
    this.editorVisible = true;
  }

  private async loadData(): Promise<void> {
    if (this.isLoading) {
      return;
    }
    this.isLoading = true;
    this.errorMessage = '';
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      const config: ServerConfig = await new ServerConfigRepository(context).load();
      this.serverUrl = config.serverUrl;
      this.apiKey = config.apiKey;
      if (this.serverUrl.length === 0) {
        this.errorMessage = localized('请先在设置中配置服务器');
        return;
      }
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      const loaded: Array<CategoryItem> = await client.fetchCategories();
      this.categories = loaded;
      try {
        this.bookmarkCategoryId = await client.fetchBookmarkLink();
      } catch (bookmarkError) {
        this.bookmarkCategoryId = '';
      }
    } catch (error) {
      this.errorMessage = describeUserFacingError(error, localized('操作失败，请重试'));
    } finally {
      this.isLoading = false;
    }
  }

  private async saveEditor(): Promise<void> {
    if (this.isSaving || this.serverUrl.length === 0) {
      return;
    }
    const name: string = this.editorName.trim();
    const search: string = this.editorTypeIndex === 1 ? this.editorSearch.trim() : '';
    if (name.length === 0) {
      this.editorError = localized('请输入分类名称');
      return;
    }
    if (this.editorTypeIndex === 1 && search.length === 0) {
      this.editorError = localized('输入搜索规则（如：language:chinese）');
      return;
    }
    this.isSaving = true;
    this.editorError = '';
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      if (this.editingCategoryId.length > 0) {
        await client.updateCategory(this.editingCategoryId, name, search, this.editorPinned);
        this.showToast(localized('分类已更新'));
      } else {
        await client.createCategory(name, search, this.editorPinned);
        this.showToast(localized('分类已创建'));
      }
      this.editorVisible = false;
      this.notifyCategoriesChanged();
      await this.loadData();
    } catch (error) {
      this.editorError = describeUserFacingError(error, localized('操作失败，请重试'));
    } finally {
      this.isSaving = false;
    }
  }

  private async linkBookmark(categoryId: string): Promise<void> {
    if (this.busyCategoryId.length > 0 || this.serverUrl.length === 0) {
      return;
    }
    this.busyCategoryId = categoryId;
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      await client.setBookmarkLink(categoryId);
      this.bookmarkCategoryId = categoryId;
      this.notifyCategoriesChanged();
      this.showToast(localized('已设为收藏夹'));
    } catch (error) {
      this.showToast(describeUserFacingError(error, localized('操作失败，请重试')));
    } finally {
      this.busyCategoryId = '';
    }
  }

  private async unlinkBookmark(): Promise<void> {
    if (this.isSaving || this.serverUrl.length === 0) {
      return;
    }
    this.isSaving = true;
    try {
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      await client.clearBookmarkLink();
      this.bookmarkCategoryId = '';
      this.notifyCategoriesChanged();
      this.showToast(localized('已取消收藏夹绑定'));
    } catch (error) {
      this.showToast(describeUserFacingError(error, localized('操作失败，请重试')));
    } finally {
      this.isSaving = false;
    }
  }

  private async confirmDeleteCategory(category: CategoryItem): Promise<void> {
    if (this.busyCategoryId.length > 0) {
      return;
    }
    try {
      const result: ConfirmDialogResult = await
        (this.getUIContext().getPromptAction().showDialog({
          title: localized('确认删除分类？'),
          message: `“${category.name}” · ${localized('删除分类不会删除其中的任何档案文件。')}`,
          buttons: [
            { text: localized('取消'), color: $r('app.color.text_secondary') },
            { text: localized('删除'), color: $r('app.color.error') }
          ]
        }) as Promise<ConfirmDialogResult>);
      if (result.index !== 1) {
        return;
      }
      this.busyCategoryId = category.id;
      const client: LanraragiApiClient = new LanraragiApiClient(this.serverUrl, this.apiKey);
      await client.deleteCategory(category.id);
      if (this.bookmarkCategoryId === category.id) {
        this.bookmarkCategoryId = '';
      }
      this.notifyCategoriesChanged();
      this.showToast(localized('分类已删除'));
      await this.loadData();
    } catch (error) {
      this.showToast(describeUserFacingError(error, localized('操作失败，请重试')));
    } finally {
      this.busyCategoryId = '';
    }
  }

  private notifyCategoriesChanged(): void {
    AppStorage.setOrCreate('lanarkCategoriesChangedToken', `${Date.now()}`);
  }

  private showToast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (error) {
      // Toast availability must not interrupt category management.
    }
  }
}
