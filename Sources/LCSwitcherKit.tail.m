
            if (rename(temporary.fileSystemRepresentation, destination.fileSystemRepresentation) != 0) {
                [fileManager removeItemAtPath:stagingDirectory error:nil];
                [strongSelf finishProgress:progress title:@"更新失败" message:@"替换插件文件失败，旧版本未被修改。"];
                return;
            }
            [fileManager removeItemAtPath:stagingDirectory error:nil];
            [strongSelf finishProgress:progress
                                    title:@"更新完成"
                                  message:[NSString stringWithFormat:@"已更新到 v%@ 并完成签名。\n请完全退出 LiveContainer 后重新打开，新版本才会加载。", release[@"version"]]];
        });
    };

    if (!signerReady) {
        NSError *error = [NSError errorWithDomain:@"LCSwitcher.Update" code:1 userInfo:@{NSLocalizedDescriptionKey: @"当前环境没有可用的 LC 签名接口"}];
        finishInstall(NO, error);
        return;
    }

    __block BOOL signCallbackDelivered = NO;
    void (^signCompletion)(BOOL, NSError *) = ^(BOOL success, NSError *signError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (signCallbackDelivered) return;
            signCallbackDelivered = YES;
            BOOL verified = success;
            if (verified) {
                BOOL (*checkSignature)(const char *) = (BOOL (*)(const char *))dlsym(RTLD_DEFAULT, "checkCodeSignature");
                if (checkSignature) {
                    verified = checkSignature(temporary.fileSystemRepresentation);
                }
            }
            finishInstall(verified, signError);
        });
    };

    if (!utils || ![utils respondsToSelector:signSelector]) {
        NSError *error = [NSError errorWithDomain:@"LCSwitcher.Update" code:1 userInfo:@{NSLocalizedDescriptionKey: @"当前 LC 未提供 ZSign 签名接口"}];
        finishInstall(NO, error);
        return;
    }

    @try {
        ((id (*)(id, SEL, NSArray *, id))objc_msgSend)(utils, signSelector,
            @[[NSURL fileURLWithPath:temporary]],
            ^(BOOL success, NSError *error) {
                signCompletion(success, error);
            });
    } @catch (NSException *exception) {
        NSError *error = [NSError errorWithDomain:@"LCSwitcher.Update" code:2 userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: @"签名接口异常"}];
        finishInstall(NO, error);
    }
}

@end

// MARK: - 原生微珠设置面板 (LCSwitcherSettingsViewController)

@interface LCSwitcherSettingsViewController : UITableViewController
@end

// MARK: - 多任务屏蔽列表

@interface LCSwitcherBlocklistViewController : UITableViewController
@end

@implementation LCSwitcherBlocklistViewController {
    NSArray<LCSwitcherAppInfo *> *_apps;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"多任务屏蔽";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(handleDone)];
    _apps = [LCSwitcher scanInstalledApps];
}

- (void)handleDone {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_apps.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"选择要屏蔽多任务的应用";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"被屏蔽的应用不会出现在多任务抽屉；从 LiveContainer 主列表启动会强制单任务，若当前有多任务窗口会先确认关闭。已在多任务中运行的应用请先关闭，否则再次启动只会切回旧窗口。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"blocklist-cell"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"blocklist-cell"];
    }
    LCSwitcherAppInfo *app = _apps[indexPath.row];
    cell.textLabel.text = app.name;
    cell.detailTextLabel.text = app.bundleId.length ? app.bundleId : app.folderName;
    cell.imageView.image = app.icon ?: [UIImage systemImageNamed:@"app"];
    cell.imageView.contentMode = UIViewContentModeScaleAspectFit;
    cell.accessoryType = LCIsFolderMultitaskBlocked(app.folderName) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    LCSwitcherAppInfo *app = _apps[indexPath.row];
    BOOL blocked = !LCIsFolderMultitaskBlocked(app.folderName);
    LCSetFolderMultitaskBlocked(app.folderName, app.appPath, blocked);
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

@end

static void LCReleaseModalHostWindowIfUnused(void);

@implementation LCSwitcherSettingsViewController {
    NSString *_sidebarStyle;
    NSString *_beadStyle;
    CGFloat _collapsedOpacity;
    CGFloat _beadScale;
    BOOL _beadAlwaysVisible;
    UILabel *_beadScaleValueLabel;
    BOOL _defaultFollowRotate;
    NSUInteger _gridColumns;
    BOOL _showAppNames;
    BOOL _showHiddenApps;
    UILabel *_opacityValueLabel;
    UITableViewCell *_checkUpdateCell;
    UIButton *_checkUpdateButton;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"液态边框与网格设置";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(handleDone)];
    _sidebarStyle = LCSharedSidebarStyle();
    _beadStyle = LCSharedBeadStyle();
    _collapsedOpacity = LCSharedCollapsedOpacity();
    _beadScale = LCSharedBeadScale();
    _beadAlwaysVisible = LCSharedBeadAlwaysVisible();
    _defaultFollowRotate = LCSharedDefaultFollowSystemOrientation();
    _gridColumns = LCSharedGridColumns();
    _showAppNames = LCSharedShowAppNames();
    _showHiddenApps = LCSharedShowHiddenApps();
    self.tableView.allowsSelection = NO;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.isViewLoaded) {
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:3] withRowAnimation:UITableViewRowAnimationNone];
    }
}

- (void)handleDone {
    [self dismissViewControllerAnimated:YES completion:^{
        LCReleaseModalHostWindowIfUnused();
    }];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCReleaseModalHostWindowIfUnused();
        });
    }
}

- (void)persistConfig {
    NSUInteger validCols = (_gridColumns == 1 || _gridColumns == 3 || _gridColumns == 4 || _gridColumns == 5 || _gridColumns == 6) ? _gridColumns : 1;
    LCSaveSharedConfigDict(@{
        @"sidebarStyle": _sidebarStyle ?: @"floatingBead",
        @"beadStyle": _beadStyle ?: @"minimalLine",
        @"collapsedOpacity": @(fmin(fmax((double)_collapsedOpacity, 0.4), 1.0)),
        @"beadScale": @(fmin(fmax((double)_beadScale, 0.7), 1.6)),
        @"beadAlwaysVisible": @(_beadAlwaysVisible),
        @"defaultFollowSystemOrientation": @(_defaultFollowRotate),
        @"gridColumns": @(validCols),
        @"showAppNames": @(_showAppNames),
        @"showHiddenApps": @(_showHiddenApps)
    });
}

+ (NSArray<NSDictionary<NSString *, NSString *> *> *)beadStyleOptions {
    return @[
        @{@"id": @"minimalLine",  @"title": @"清透冰晶"},
        @{@"id": @"glassCapsule", @"title": @"柔雾磨砂"},
        @{@"id": @"neonGlow",     @"title": @"青紫流光"},
        @{@"id": @"obsidianDot",  @"title": @"烟熏深玻"},
        @{@"id": @"auroraPill",   @"title": @"极光幻彩"}
    ];
}

- (NSString *)titleForBeadStyle:(NSString *)styleId {
    for (NSDictionary<NSString *, NSString *> *opt in [[self class] beadStyleOptions]) {
        if ([opt[@"id"] isEqualToString:styleId]) return opt[@"title"];
    }
    return @"清透冰晶";
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) {
        return [_sidebarStyle isEqualToString:@"floatingBead"] ? 5 : 1;
    }
    if (section == 1) {
        return 3;
    }
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"手势与液态边框";
    if (section == 1) return @"抽屉网格布局";
    if (section == 2) return @"单开模式";
    if (section == 3) return @"多任务屏蔽";
    return @"版本与更新";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"单任务与多任务实时共用；按住液态边框 0.5 秒可上下拖动或左右换边。大小与透明度即时生效。";
    }
    if (section == 1) {
        return @"支持列表 / 3/4/5 列 / 轮盘切换、隐藏应用名与显示隐藏应用；关闭显示时，正在运行的隐藏应用仍会保留。抽屉内长按应用可直接关闭对应进程。";
    }
    if (section == 2) {
        return @"开启后单开应用默认随系统重力感应与竖排锁自由旋转（可在抽屉内按单应用随时切换）。";
    }
    if (section == 3) {
        return @"屏蔽的应用不会出现在多任务抽屉；从 LiveContainer 主列表启动会强制单任务，若当前有多任务窗口会先确认关闭。";
    }
    return @"自动检查更新每 6 小时执行一次；更新会下载并替换当前插件，完全退出 LiveContainer 后重新打开生效。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"唤出方式";
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"液态边框", @"边缘手势"]];
            seg.selectedSegmentIndex = [_sidebarStyle isEqualToString:@"edgeSwipe"] ? 1 : 0;
            [seg addTarget:self action:@selector(handleSidebarStyleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = seg;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"液态边框质感";
            UIButton *menuBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
            cfg.title = [self titleForBeadStyle:_beadStyle];
            cfg.image = [UIImage systemImageNamed:@"chevron.up.chevron.down"];
            cfg.imagePlacement = NSDirectionalRectEdgeTrailing;
            cfg.imagePadding = 4.0;
            cfg.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
            menuBtn.configuration = cfg;
            menuBtn.showsMenuAsPrimaryAction = YES;

            __weak typeof(self) weakSelf = self;
            NSMutableArray<UIAction *> *actions = [NSMutableArray array];
            for (NSDictionary<NSString *, NSString *> *opt in [[self class] beadStyleOptions]) {
                NSString *sid = opt[@"id"];
                NSString *title = opt[@"title"];
                UIAction *act = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(__kindof UIAction * _Nonnull action) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) return;
                    strongSelf->_beadStyle = sid;
                    [strongSelf persistConfig];
                    [strongSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
                }];
                act.state = [_beadStyle isEqualToString:sid] ? UIMenuElementStateOn : UIMenuElementStateOff;
                [actions addObject:act];
            }
            menuBtn.menu = [UIMenu menuWithTitle:@"" children:actions];
            [menuBtn sizeToFit];
            cell.accessoryView = menuBtn;
        } else if (indexPath.row == 2) {
            UIStackView *vStack = [[UIStackView alloc] init];
            vStack.axis = UILayoutConstraintAxisVertical;
            vStack.spacing = 6.0;
            vStack.translatesAutoresizingMaskIntoConstraints = NO;

            UIStackView *hStack = [[UIStackView alloc] init];
            hStack.axis = UILayoutConstraintAxisHorizontal;
            UILabel *titleLbl = [[UILabel alloc] init];
            titleLbl.text = @"液态边框透明度";
            titleLbl.font = [UIFont systemFontOfSize:16.0];
            UILabel *valLbl = [[UILabel alloc] init];
            valLbl.text = [NSString stringWithFormat:@"%d%%", (int)lroundf((float)_collapsedOpacity * 100.0f)];
            valLbl.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
            valLbl.textColor = [UIColor secondaryLabelColor];
            _opacityValueLabel = valLbl;
            [hStack addArrangedSubview:titleLbl];
            [hStack addArrangedSubview:valLbl];

            UISlider *slider = [[UISlider alloc] init];
            slider.minimumValue = 0.40f;
            slider.maximumValue = 1.00f;
            slider.value = (float)_collapsedOpacity;
            slider.continuous = YES;
            [slider addTarget:self action:@selector(handleOpacityChanged:) forControlEvents:UIControlEventValueChanged];

            [vStack addArrangedSubview:hStack];
            [vStack addArrangedSubview:slider];
            [cell.contentView addSubview:vStack];
            [NSLayoutConstraint activateConstraints:@[
                [vStack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10.0],
                [vStack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10.0],
                [vStack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
                [vStack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0]
            ]];
        } else if (indexPath.row == 3) {
            UIStackView *vStack = [[UIStackView alloc] init];
            vStack.axis = UILayoutConstraintAxisVertical;
            vStack.spacing = 6.0;
            vStack.translatesAutoresizingMaskIntoConstraints = NO;

            UIStackView *hStack = [[UIStackView alloc] init];
            hStack.axis = UILayoutConstraintAxisHorizontal;
            UILabel *titleLbl = [[UILabel alloc] init];
            titleLbl.text = @"液态边框大小";
            titleLbl.font = [UIFont systemFontOfSize:16.0];
            UILabel *valLbl = [[UILabel alloc] init];
            valLbl.text = [NSString stringWithFormat:@"%d%%", (int)lroundf((float)_beadScale * 100.0f)];
            valLbl.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
            valLbl.textColor = [UIColor secondaryLabelColor];
            _beadScaleValueLabel = valLbl;
            [hStack addArrangedSubview:titleLbl];
            [hStack addArrangedSubview:valLbl];

            UISlider *slider = [[UISlider alloc] init];
            slider.minimumValue = 0.70f;
            slider.maximumValue = 1.60f;
            slider.value = (float)_beadScale;
            slider.continuous = YES;
            slider.accessibilityLabel = @"液态边框大小";
            [slider addTarget:self action:@selector(handleBeadScaleChanged:) forControlEvents:UIControlEventValueChanged];

            [vStack addArrangedSubview:hStack];
            [vStack addArrangedSubview:slider];
            [cell.contentView addSubview:vStack];
            [NSLayoutConstraint activateConstraints:@[
                [vStack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10.0],
                [vStack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10.0],
                [vStack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
                [vStack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0]
            ]];
        } else {
            cell.textLabel.text = @"常驻显示";
            cell.detailTextLabel.text = @"没有运行中的应用时也显示微珠";
            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = _beadAlwaysVisible;
            [sw addTarget:self action:@selector(handleBeadAlwaysVisibleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        }
    } else if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"展示样式";
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"列表", @"3列", @"4列", @"5列", @"轮盘"]];
            seg.selectedSegmentIndex = (_gridColumns == 1) ? 0
                : ((_gridColumns == 3) ? 1
                : ((_gridColumns == 4) ? 2
                : ((_gridColumns == 6) ? 4 : 3)));
            [seg addTarget:self action:@selector(handleGridColumnsChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = seg;
        } else if (indexPath.row == 1) {
            cell.textLabel.text = @"宫格显示应用名";
            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = _showAppNames;
            [sw addTarget:self action:@selector(handleShowNamesChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        } else {
            cell.textLabel.text = @"显示隐藏应用";
            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = _showHiddenApps;
            [sw addTarget:self action:@selector(handleShowHiddenAppsChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
        }
    } else if (indexPath.section == 2) {
        cell.textLabel.text = @"单开默认随系统旋转";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = _defaultFollowRotate;
        [sw addTarget:self action:@selector(handleRotateDefaultChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.section == 3) {
        cell.textLabel.text = [NSString stringWithFormat:@"屏蔽应用（%ld）", (long)LCBlocklistCount()];
        UIButton *manageButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [manageButton setTitle:@"管理" forState:UIControlStateNormal];
        manageButton.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [manageButton addTarget:self action:@selector(handleManageBlocklistTapped) forControlEvents:UIControlEventTouchUpInside];
        [manageButton sizeToFit];
        cell.accessoryView = manageButton;
    } else {
        cell.textLabel.text = [NSString stringWithFormat:@"当前版本 v%@", LCSwitcherVersionString];
        UIButton *checkButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [checkButton setTitle:@"检查更新" forState:UIControlStateNormal];
        checkButton.titleLabel.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
        [checkButton addTarget:self action:@selector(handleCheckUpdateTapped) forControlEvents:UIControlEventTouchUpInside];
        [checkButton sizeToFit];
        cell.accessoryView = checkButton;
        _checkUpdateCell = cell;
        _checkUpdateButton = checkButton;
    }

    return cell;
}

- (void)handleManageBlocklistTapped {
    LCSwitcherBlocklistViewController *vc = [[LCSwitcherBlocklistViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)handleGridColumnsChanged:(UISegmentedControl *)seg {
    switch (seg.selectedSegmentIndex) {
        case 0: _gridColumns = 1; break;
        case 1: _gridColumns = 3; break;
        case 2: _gridColumns = 4; break;
        case 3: _gridColumns = 5; break;
        default: _gridColumns = 6; break;
    }
    [self persistConfig];
}

- (void)handleShowNamesChanged:(UISwitch *)sw {
    _showAppNames = sw.isOn;
    [self persistConfig];
}

- (void)handleShowHiddenAppsChanged:(UISwitch *)sw {
    _showHiddenApps = sw.isOn;
    [self persistConfig];
}

- (void)handleSidebarStyleChanged:(UISegmentedControl *)seg {
    _sidebarStyle = (seg.selectedSegmentIndex == 1) ? @"edgeSwipe" : @"floatingBead";
    [self persistConfig];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationAutomatic];
}

- (void)handleBeadAlwaysVisibleChanged:(UISwitch *)sender {
    _beadAlwaysVisible = sender.isOn;
    [self persistConfig];
    if (sender.isOn) {
        [LCSwitcher setupIfNeeded];
    }
}

- (void)handleBeadScaleChanged:(UISlider *)slider {
    CGFloat stepped = roundf(slider.value * 20.0f) / 20.0f;
    _beadScale = fmin(1.60, fmax(0.70, stepped));
    slider.value = (float)_beadScale;
    _beadScaleValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf((float)_beadScale * 100.0f)];
    [self persistConfig];
}

- (void)handleOpacityChanged:(UISlider *)slider {
    CGFloat stepped = roundf(slider.value * 20.0f) / 20.0f;
    _collapsedOpacity = stepped;
    _opacityValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf((float)stepped * 100.0f)];
    [self persistConfig];
}

- (void)handleCheckUpdateTapped {
    // 合并版统一走 LCStrengthen 的更新器：它知道自己的 Release、会校验 SHA-256
    // 并原子替换 Tweaks 里的 dylib。
    Class gridChecker = NSClassFromString(@"LGUpdateChecker");
    SEL sharedSel = NSSelectorFromString(@"shared");
    SEL checkSel = NSSelectorFromString(@"checkUserInitiated:");
    if (gridChecker && [gridChecker respondsToSelector:sharedSel]) {
        id checker = ((id (*)(id, SEL))objc_msgSend)(gridChecker, sharedSel);
        if (checker && [checker respondsToSelector:checkSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(checker, checkSel, YES);
            return;
        }
    }
    UITableViewCell *cell = _checkUpdateCell;
    UIButton *button = _checkUpdateButton;
    if (!cell || !button) {
        [[LCSwitcherUpdateChecker sharedChecker] checkForUpdatesUserInitiated:YES completion:nil];
        return;
    }

    UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    spinner.color = [UIColor secondaryLabelColor];
    [spinner startAnimating];
    [UIView transitionWithView:cell duration:0.18 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
        cell.accessoryView = spinner;
    } completion:nil];

    __weak typeof(self) weakSelf = self;
    [[LCSwitcherUpdateChecker sharedChecker] checkForUpdatesUserInitiated:YES completion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        UITableViewCell *currentCell = strongSelf->_checkUpdateCell;
        UIButton *currentButton = strongSelf->_checkUpdateButton;
        if (!currentCell || !currentButton) return;
        [spinner stopAnimating];
        [UIView transitionWithView:currentCell duration:0.18 options:UIViewAnimationOptionTransitionCrossDissolve animations:^{
            currentCell.accessoryView = currentButton;
        } completion:nil];
    }];
}

- (void)handleRotateDefaultChanged:(UISwitch *)sw {
    _defaultFollowRotate = sw.isOn;
    [self persistConfig];
    // 立即对当前单开应用重算并应用，而不是等下次重启才生效
    if (!gIsMultitaskHostMode) {
        NSString *folder = [LCSwitcher currentGuestFolderName];
        gForceAutoRotateEnabled = LCLoadForceAutoRotateForFolder(folder);
        LCInstallOrientationHooksIfNeeded();
        LCRefreshInterfaceOrientationsNow();
    }
}

@end

static UIWindow *gLCModalHostWindow = nil;
static __weak UIWindow *gLCModalPreviousKeyWindow = nil;

static UIWindow *LCCurrentKeyWindow(void) {
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return nil;
}

static void LCReleaseModalHostWindowIfUnused(void) {
    if (!gLCModalHostWindow) return;
    UIViewController *root = gLCModalHostWindow.rootViewController;
    if (!root.presentedViewController || root.presentedViewController.isBeingDismissed) {
        UIWindow *previousKey = gLCModalPreviousKeyWindow;
        UIWindow *modalWindow = gLCModalHostWindow;
        modalWindow.hidden = YES;
        modalWindow.rootViewController = nil;
        gLCModalHostWindow = nil;
        gLCModalPreviousKeyWindow = nil;
        // 设置浮层用过 makeKeyAndVisible，隐藏后必须把 key 还给原来的窗口，
        // 否则键盘焦点 / 画中画取源窗口 / 旋转策略都会继续指向这个空窗口。
        if (previousKey && !previousKey.hidden && previousKey.windowScene == modalWindow.windowScene) {
            [previousKey makeKeyWindow];
        }
    }
}

static UIViewController *LCEnsureTopLevelModalHostController(void) {
    UIWindowScene *activeScene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            if (s.activationState == UISceneActivationStateForegroundActive) {
                activeScene = (UIWindowScene *)s;
                break;
            }
            if (!activeScene) activeScene = (UIWindowScene *)s;
        }
    }
    if (!activeScene) return nil;

    if (!gLCModalHostWindow) {
        UIWindow *win = [[UIWindow alloc] initWithWindowScene:activeScene];
        win.windowLevel = UIWindowLevelAlert + 80.0;
        win.backgroundColor = [UIColor clearColor];
        UIViewController *root = [[UIViewController alloc] init];
        root.view.backgroundColor = [UIColor clearColor];
        win.rootViewController = root;
        gLCModalHostWindow = win;
    } else if (activeScene && gLCModalHostWindow.windowScene != activeScene) {
        // 多场景（iPad 分屏 / scene 重连）后复用旧窗口会 present 到不可见场景
        gLCModalHostWindow.windowScene = activeScene;
    }
    UIWindow *currentKey = LCCurrentKeyWindow();
    if (currentKey && currentKey != gLCModalHostWindow && currentKey.windowScene == activeScene) {
        gLCModalPreviousKeyWindow = currentKey;
    }
    gLCModalHostWindow.hidden = NO;
    [gLCModalHostWindow makeKeyAndVisible];
    UIViewController *top = gLCModalHostWindow.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

// 启动确认框必须挂在 LC 自己的普通窗口上。
// 不能用 LCEnsureTopLevelModalHostController：那会创建 UIWindowLevelAlert+80 的
// 透明模态窗口并 makeKeyAndVisible，弹窗关掉后它仍然是 key window，
// 触摸全被这层透明窗口吃掉，表现就是 LC 卡死。
static UIViewController *LCLaunchAlertPresenterViewController(void) {
    UIWindow *fallback = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        for (UIWindow *w in ws.windows) {
            if (w.hidden || !w.rootViewController) continue;
            if ([NSStringFromClass([w class]) isEqualToString:@"LCSwitcherOverlayWindow"]) continue;
            if (gLCModalHostWindow && w == gLCModalHostWindow) continue;
            if (w.isKeyWindow) {
                fallback = w;
                break;
            }
            if (!fallback) fallback = w;
        }
        if (fallback.isKeyWindow) break;
    }
    UIViewController *top = fallback.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

static UIViewController *LCTopMostPresenterViewController(void) {
    UIViewController *modalRoot = LCEnsureTopLevelModalHostController();
    if (modalRoot) return modalRoot;
    UIWindow *keyWin = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        for (UIWindow *w in ws.windows) {
            if (w.hidden || !w.rootViewController) continue;
            if ([NSStringFromClass([w class]) isEqualToString:@"LCSwitcherOverlayWindow"]) continue;
            if (w.isKeyWindow) { keyWin = w; break; }
            if (!keyWin) keyWin = w;
        }
        if (keyWin) break;
    }
    UIViewController *top = keyWin.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

static void LCPresentBeadSettingsSheet(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *presenter = LCEnsureTopLevelModalHostController();
        if (!presenter) return;
        if ([presenter isKindOfClass:[UINavigationController class]]) {
            UIViewController *topVC = ((UINavigationController *)presenter).topViewController;
            if ([topVC isKindOfClass:[LCSwitcherSettingsViewController class]]) return;
        }
        LCSwitcherSettingsViewController *vc = [[LCSwitcherSettingsViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [presenter presentViewController:nav animated:YES completion:^{
            // present 失败时这个全屏透明窗口会吞掉所有触摸，必须立刻回收
            if (!presenter.presentedViewController) {
                LCReleaseModalHostWindowIfUnused();
            }
        }];
    });
}

@interface LCSwitcherNavBarActionTarget : NSObject
+ (instancetype)sharedTarget;
- (void)openBeadSettings;
@end

@implementation LCSwitcherNavBarActionTarget
+ (instancetype)sharedTarget {
    static LCSwitcherNavBarActionTarget *s = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ s = [[self alloc] init]; });
    return s;
}
- (void)openBeadSettings {
    LCPresentBeadSettingsSheet();
}
@end

static void LCInspectAndAttachNavBarSettingsButtonInVC(UIViewController *vc) {
    if (!vc) return;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UIViewController *top = ((UINavigationController *)vc).topViewController;
        NSString *t = top.navigationItem.title.length ? top.navigationItem.title : (top.title ?: @"");
        NSString *lower = t.lowercaseString;
        if ([lower containsString:@"multitask"] || [t containsString:@"多任务"]) {
            BOOL alreadyAdded = NO;
            for (UIBarButtonItem *item in top.navigationItem.rightBarButtonItems) {
                if ([item.accessibilityIdentifier isEqualToString:@"LCSwitcherSettingsBarButton"]) {
                    alreadyAdded = YES;
                    break;
                }
            }
            if (!alreadyAdded) {
                UIBarButtonItem *btn = [[UIBarButtonItem alloc] initWithTitle:@"边框设置"
                                                                        style:UIBarButtonItemStylePlain
                                                                       target:[LCSwitcherNavBarActionTarget sharedTarget]
                                                                       action:@selector(openBeadSettings)];
                btn.accessibilityIdentifier = @"LCSwitcherSettingsBarButton";
                NSMutableArray<UIBarButtonItem *> *items = [NSMutableArray arrayWithArray:top.navigationItem.rightBarButtonItems ?: @[]];
                [items addObject:btn];
                top.navigationItem.rightBarButtonItems = items;
            }
        }
    }
    if (vc.presentedViewController) {
        LCInspectAndAttachNavBarSettingsButtonInVC(vc.presentedViewController);
    }
    for (UIViewController *child in vc.childViewControllers) {
        LCInspectAndAttachNavBarSettingsButtonInVC(child);
    }
}

static void LCAttachBeadSettingsButtonToMultitaskNavBarIfNeeded(void) {
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        for (UIWindow *w in ws.windows) {
            if (w.hidden || !w.rootViewController) continue;
            if ([NSStringFromClass([w class]) isEqualToString:@"LCSwitcherOverlayWindow"]) continue;
            LCInspectAndAttachNavBarSettingsButtonInVC(w.rootViewController);
        }
    }
}

// MARK: - 单任务透明穿透悬浮窗口 (LCSwitcherOverlayWindow)

@interface LCSwitcherOverlayController : UIViewController

@property (nonatomic, strong) LCSwitcherBeadView *beadView;
@property (nonatomic, strong) LCSwitcherDrawerView *drawerView;
@property (nonatomic, strong) UIView *dimmingMaskView;
@property (nonatomic, strong) LCSwitcherHandoffView *transitionOverlayView;

@property (nonatomic, assign) BOOL isDrawerOpen;
@property (nonatomic, assign) BOOL isBeadPinnedRight;
@property (nonatomic, assign) CGFloat beadCenterYRatio;

- (UIView *)resolveHitTestAtPoint:(CGPoint)point inWindow:(UIWindow *)window withEvent:(UIEvent *)event;
- (void)setDrawerOpen:(BOOL)open animated:(BOOL)animated;
- (void)resetInactivityTimer;
- (void)updateLayoutForCanvasSize:(CGSize)size;
- (BOOL)isActiveMultitaskTrueFullscreen;
- (BOOL)toggleActiveMultitaskTrueFullscreen;

@end

@interface LCSwitcherOverlayWindow : UIWindow
@property (nonatomic, weak) LCSwitcherOverlayController *overlayController;
@end

@implementation LCSwitcherOverlayWindow

- (instancetype)initWithWindowScene:(UIWindowScene *)windowScene {
    self = [super initWithWindowScene:windowScene];
    if (self) {
        self.accessibilityIdentifier = @"LCSwitcherOverlayWindow";
    }
    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.overlayController) return nil;
    return [self.overlayController resolveHitTestAtPoint:point inWindow:self withEvent:event];
}

@end

// MARK: - 单任务悬浮窗口根控制器实现 (LCSwitcherOverlayController)

@implementation LCSwitcherOverlayController {
    NSTimer *_inactivityTimer;
    CGFloat _beadSize;
    CGFloat _drawerWidth;
    UIView *_edgeSwipeView;
    NSString *_sharedSidebarStyle;
    NSString *_sharedBeadStyle;
    CGFloat _sharedCollapsedOpacity;
    CGFloat _sharedBeadScale;
    BOOL _sharedBeadAlwaysVisible;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    _beadSize = 44.0;
    _drawerWidth = 280.0;
    _beadCenterYRatio = 0.45;
    _isBeadPinnedRight = YES;
    _sharedSidebarStyle = @"floatingBead";
    _sharedBeadStyle = @"minimalLine";
    _sharedCollapsedOpacity = 0.80;
    _sharedBeadScale = LCSharedBeadScale();
    _sharedBeadAlwaysVisible = LCSharedBeadAlwaysVisible();

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(reloadSharedConfig)
                                                 name:LCSwitcherConfigDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(refreshAppList)
                                                 name:LCSwitcherMultitaskBlocklistDidChangeNotification
                                               object:nil];

    [self setupComponents];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateLayoutForCanvasSize:self.view.bounds.size];
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        [weakSelf updateLayoutForCanvasSize:size];
    } completion:nil];
}

- (UIView *)resolveHitTestAtPoint:(CGPoint)point inWindow:(UIWindow *)window withEvent:(UIEvent *)event {
    if (self.transitionOverlayView.alpha > 0.05) {
        CGPoint p = [self.transitionOverlayView convertPoint:point fromView:window];
        return [self.transitionOverlayView hitTest:p withEvent:event];
    }

    CGPoint viewPoint = [self.view convertPoint:point fromView:window];
    // 关闭动画的 0.28s 内 isDrawerOpen 已经是 NO，但面板还看得见；
    // 只按 isDrawerOpen 判断会让这一下触摸穿透到下层 App，改成同时看 alpha。
    BOOL drawerVisible = self.isDrawerOpen || self.drawerView.alpha > 0.01;
    if (drawerVisible) {
        if (CGRectContainsPoint(self.drawerView.frame, viewPoint)) {
            CGPoint p = [self.drawerView convertPoint:point fromView:window];
            return [self.drawerView hitTest:p withEvent:event] ?: self.drawerView;
        }
        if (CGRectContainsPoint(self.dimmingMaskView.frame, viewPoint)) {
            return self.dimmingMaskView;
        }
    }

    if ([_sharedSidebarStyle isEqualToString:@"edgeSwipe"]) {
        if (!_edgeSwipeView.hidden && CGRectContainsPoint(_edgeSwipeView.frame, viewPoint)) {
            return _edgeSwipeView;
        }
        return nil;
    }

    CGRect beadHitFrame = CGRectInset(self.beadView.frame, -24.0, -16.0);
    if (!self.beadView.hidden && CGRectContainsPoint(beadHitFrame, viewPoint)) {
        CGPoint p = [self.beadView convertPoint:point fromView:window];
        return [self.beadView hitTest:p withEvent:event] ?: self.beadView;
    }

    // 透传给沙盒客态界面
    return nil;
}

- (void)setupComponents {
    // 1. 半透明遮罩（点击或滑动外部任意位置自动关闭侧边栏）
    self.dimmingMaskView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.dimmingMaskView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.dimmingMaskView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.4];
    self.dimmingMaskView.alpha = 0.0;
    UITapGestureRecognizer *maskTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleMaskTap)];
    [self.dimmingMaskView addGestureRecognizer:maskTap];
    UIPanGestureRecognizer *maskPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleMaskPan:)];
    [self.dimmingMaskView addGestureRecognizer:maskPan];
    [self.view addSubview:self.dimmingMaskView];

    // 2. 侧边抽屉面板（默认隐藏收起，避免多任务首次拉起时自动展开）
    self.drawerView = [[LCSwitcherDrawerView alloc] initWithFrame:CGRectZero];
    self.drawerView.alpha = 0.0;
    __weak typeof(self) weakSelf = self;
    self.drawerView.onClose = ^{
        [weakSelf setDrawerOpen:NO animated:YES];
    };
    self.drawerView.onReturnHome = ^{
        [weakSelf setDrawerOpen:NO animated:YES];
        [LCSwitcher presentTransitionAndReturnHomeWithCompletion:nil];
    };
    self.drawerView.onLongPressHome = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:NO animated:YES];
        [weakSelf closeAllMultitaskProcesses];
    };
    self.drawerView.onToggleTrueFullscreen = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        BOOL active = [weakSelf toggleActiveMultitaskTrueFullscreen];
        [weakSelf.drawerView setTrueFullscreenActive:active];
    };
    self.drawerView.onOpenSettings = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:NO animated:YES];
        LCPresentBeadSettingsSheet();
    };
    self.drawerView.onLongPressApp = ^(LCSwitcherAppInfo *app) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
        [feedback impactOccurred];
        if (gIsMultitaskHostMode) {
            [weakSelf closeMultitaskProcessForApp:app];
        }
    };
    self.drawerView.onToggleAutoRotate = ^(BOOL enabled) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        NSString *runningFolder = [LCSwitcher currentGuestFolderName];
        LCSaveForceAutoRotateForFolder(runningFolder, enabled);
        LCInstallOrientationHooksIfNeeded();
        LCRefreshInterfaceOrientationsNow();
    };
    self.drawerView.onChangeScreenScale = ^(CGFloat scale) {
        if (gIsMultitaskHostMode) {
            id gnoix = LCGnoixBridge();
            if (gnoix) {
                SEL scaleSel = NSSelectorFromString(@"setFocusedScale:");
                if ([gnoix respondsToSelector:scaleSel]) {
                    ((void (*)(id, SEL, CGFloat))objc_msgSend)(gnoix, scaleSel, scale);
                }
                return;
            }
        }
        NSString *runningFolder = [LCSwitcher currentGuestFolderName];
        LCSaveScreenScaleForFolder(runningFolder, scale);
        LCApplyScreenScaleNow();
    };
    self.drawerView.onTogglePiP = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:NO animated:YES];
        [[LCPictureInPictureManager sharedManager] togglePiPWithCompletion:^(BOOL active, NSString * _Nullable errorMessage) {
            [weakSelf.drawerView setPiPActive:active];
            if (errorMessage.length) {
                NSLog(@"[LCSwitcher] ⚠️ %@", errorMessage);
            }
        }];
    };
    [LCPictureInPictureManager sharedManager].onPiPStateChanged = ^(BOOL active) {
        [weakSelf.drawerView setPiPActive:active];
    };
    self.drawerView.onSelectApp = ^(LCSwitcherAppInfo *app) {
        [weakSelf handleAppSelected:app];
    };
    self.drawerView.onUserInteraction = ^{
        [weakSelf resetInactivityTimer];
    };
    [self.view addSubview:self.drawerView];

    // 3. 贴边悬浮微珠（胶囊微珠形状，支持点击与向内侧滑呼出抽屉）
    self.beadView = [[LCSwitcherBeadView alloc] initWithFrame:CGRectMake(0, 0, 10.0, 60.0)];
    self.beadView.onTap = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:!weakSelf.isDrawerOpen animated:YES];
    };
    self.beadView.onSwipeToOpen = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:YES animated:YES];
    };
    self.beadView.onPanMoved = ^(CGPoint center) {
        [weakSelf resetInactivityTimer];
    };
    self.beadView.onPanEnded = ^(CGPoint center) {
        [weakSelf handleBeadPanEnded:center];
    };
    self.beadView.onUserInteraction = ^{
        [weakSelf resetInactivityTimer];
    };
    [self.view addSubview:self.beadView];

    // 3.5 边缘手势隐形热区（唤出方式切为「边缘手势」时生效）
    _edgeSwipeView = [[UIView alloc] initWithFrame:CGRectZero];
    _edgeSwipeView.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.004];
    _edgeSwipeView.userInteractionEnabled = YES;
    UIPanGestureRecognizer *edgePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEdgeSwipePan:)];
    [_edgeSwipeView addGestureRecognizer:edgePan];
    [self.view addSubview:_edgeSwipeView];

    // 4. 全屏平滑过渡交接遮罩
    self.transitionOverlayView = [[LCSwitcherHandoffView alloc] initWithFrame:self.view.bounds];
    self.transitionOverlayView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.transitionOverlayView];

    [self loadSavedBeadPosition];
    [self reloadSharedConfig];
    CGSize canvasSize = (self.view.bounds.size.width > 0 && self.view.bounds.size.height > 0) ? self.view.bounds.size : [UIScreen mainScreen].bounds.size;
    [self updateLayoutForCanvasSize:canvasSize];
    [self resetInactivityTimer];
}

- (void)reloadSharedConfig {
    [self loadSavedBeadPosition];
    _sharedSidebarStyle = LCSharedSidebarStyle();
    _sharedBeadStyle = LCSharedBeadStyle();
    _sharedCollapsedOpacity = LCSharedCollapsedOpacity();
    _sharedBeadScale = LCSharedBeadScale();
    _sharedBeadAlwaysVisible = LCSharedBeadAlwaysVisible();
    [self.beadView applyBeadStyle:_sharedBeadStyle];
    BOOL isEdge = [_sharedSidebarStyle isEqualToString:@"edgeSwipe"];
    self.beadView.hidden = isEdge;
    _edgeSwipeView.hidden = !isEdge;
    if (!self.isDrawerOpen && !isEdge) {
        self.beadView.alpha = _sharedCollapsedOpacity;
    }
    if (_sharedBeadAlwaysVisible) {
        // 从“关闭”切到“打开”时，覆盖层可能刚被收起；这里立刻把它放回前台。
        if (self.view.window) self.view.window.hidden = NO;
        if (self.view.superview) self.view.superview.hidden = NO;
    }
    CGSize canvasSize = (self.view.bounds.size.width > 0 && self.view.bounds.size.height > 0) ? self.view.bounds.size : [UIScreen mainScreen].bounds.size;
    [self updateLayoutForCanvasSize:canvasSize];
    if (self.isDrawerOpen) {
        [self refreshAppList];
    }
}

- (void)handleEdgeSwipePan:(UIPanGestureRecognizer *)gesture {
    if (![_sharedSidebarStyle isEqualToString:@"edgeSwipe"] || self.isDrawerOpen) return;
    if (gesture.state == UIGestureRecognizerStateChanged || gesture.state == UIGestureRecognizerStateEnded) {
        CGPoint trans = [gesture translationInView:self.view];
        CGPoint vel = [gesture velocityInView:self.view];
        BOOL swipedInward = _isBeadPinnedRight
            ? (trans.x < -16.0 || vel.x < -140.0)
            : (trans.x > 16.0 || vel.x > 140.0);
        if (swipedInward) {
            gesture.state = UIGestureRecognizerStateCancelled;
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
            [self setDrawerOpen:YES animated:YES];
        }
    }
}

- (void)loadSavedBeadPosition {
    // 优先读取全局共享配置（所有单开/多任务应用共用最新微珠位置）
    NSDictionary *sharedCfg = LCLoadSharedConfig();
    NSNumber *sharedRatio = sharedCfg[@"beadCenterYRatio"];
    NSNumber *sharedPinnedRight = sharedCfg[@"beadPinnedRight"];
    if ([sharedRatio isKindOfClass:[NSNumber class]]) {
        double v = sharedRatio.doubleValue;
        if (v >= 0.0 && v <= 1.0) {
            _beadCenterYRatio = (CGFloat)v;
        }
    } else {
        double savedRatio = [[NSUserDefaults standardUserDefaults] doubleForKey:@"LCSwitcher_BeadCenterYRatio"];
        if (savedRatio > 0.1 && savedRatio < 0.9) {
            _beadCenterYRatio = (CGFloat)savedRatio;
        }
    }
    if ([sharedPinnedRight isKindOfClass:[NSNumber class]]) {
        _isBeadPinnedRight = sharedPinnedRight.boolValue;
    } else if ([[NSUserDefaults standardUserDefaults] objectForKey:@"LCSwitcher_BeadPinnedRight"]) {
        _isBeadPinnedRight = [[NSUserDefaults standardUserDefaults] boolForKey:@"LCSwitcher_BeadPinnedRight"];
    }
}

- (void)saveBeadPosition {
    // 写入全局共享配置，确保所有应用切入时统一记住最新位置
    NSString *path = LCSharedConfigPath();
    if (path.length) {
        NSMutableDictionary *merged = [LCLoadSharedConfig() mutableCopy] ?: [NSMutableDictionary dictionary];
        merged[@"beadCenterYRatio"] = @((double)_beadCenterYRatio);
        merged[@"beadPinnedRight"] = @(_isBeadPinnedRight);
        [merged writeToFile:path atomically:YES];
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:(double)_beadCenterYRatio forKey:@"LCSwitcher_BeadCenterYRatio"];
    [ud setBool:_isBeadPinnedRight forKey:@"LCSwitcher_BeadPinnedRight"];
    [ud synchronize];
}

- (void)updateLayoutForCanvasSize:(CGSize)size {
    if (size.width <= 0 || size.height <= 0) return;

    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGFloat safeTop = insets.top > 0 ? insets.top : 44.0;
    CGFloat safeBottom = insets.bottom > 0 ? insets.bottom : 34.0;
    CGFloat beadW = 30.0 * _sharedBeadScale;
    CGFloat beadH = 96.0 * _sharedBeadScale;
    CGFloat edgeInset = 0.0;
    CGFloat usableHeight = MAX(size.height - safeTop - safeBottom - beadH, 100.0);

    CGFloat targetY = safeTop + usableHeight * _beadCenterYRatio;
    CGFloat targetX = _isBeadPinnedRight ? (size.width - beadW - edgeInset) : edgeInset;

    self.beadView.isPinnedRight = _isBeadPinnedRight;
    self.beadView.frame = CGRectMake(targetX, targetY, beadW, beadH);

    CGFloat edgeW = 24.0;
    CGFloat edgeX = _isBeadPinnedRight ? (size.width - edgeW) : 0.0;
    _edgeSwipeView.frame = CGRectMake(edgeX, safeTop + 20.0, edgeW, MAX(size.height - safeTop - safeBottom - 40.0, 120.0));

    // 轮盘模式：贴边全高画布，不再用居中玻璃抽屉
    BOOL isWheelMode = (LCSharedGridColumns() == 6);
    BOOL isListMode = (LCSharedGridColumns() == 1);
    CGFloat maxDrawerH = MAX(size.height - safeTop - safeBottom - 36.0, 240.0);
    CGFloat drawerH = isWheelMode ? MAX(size.height - safeTop - safeBottom, 320.0)
                                  : MIN(isListMode ? 404.0 : 368.0, maxDrawerH);
    CGFloat drawerY = isWheelMode ? safeTop
                                  : safeTop + (size.height - safeTop - safeBottom - drawerH) / 2.0;
    CGFloat drawerActualW = isWheelMode ? MIN(214.0, size.width - 16.0)
                                        : MIN(isListMode ? 260.0 : 296.0, size.width - 28.0);

    if (CGAffineTransformIsIdentity(self.drawerView.transform)) {
        if (self.isDrawerOpen) {
            CGFloat drawerEdgeInset = isWheelMode ? 0.0 : 10.0;
            CGFloat drawerX = _isBeadPinnedRight ? (size.width - drawerActualW - drawerEdgeInset) : drawerEdgeInset;
            self.drawerView.frame = CGRectMake(drawerX, drawerY, drawerActualW, drawerH);
        } else {
            CGFloat drawerHiddenX = _isBeadPinnedRight ? (size.width + 24.0) : (-drawerActualW - 24.0);
            self.drawerView.frame = CGRectMake(drawerHiddenX, drawerY, drawerActualW, drawerH);
        }
    }
}

- (void)handleBeadPanEnded:(CGPoint)center {
    CGSize size = self.view.bounds.size;
    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGFloat safeTop = insets.top > 0 ? insets.top : 44.0;
    CGFloat safeBottom = insets.bottom > 0 ? insets.bottom : 34.0;
    CGFloat beadW = 30.0 * _sharedBeadScale;
    CGFloat beadH = 96.0 * _sharedBeadScale;
    CGFloat edgeInset = 0.0;
    CGFloat usableHeight = MAX(size.height - safeTop - safeBottom - beadH, 100.0);

    CGFloat clampedY = MIN(MAX(center.y, safeTop + beadH / 2.0), size.height - safeBottom - beadH / 2.0);
    _beadCenterYRatio = MIN(MAX((clampedY - safeTop - beadH / 2.0) / usableHeight, 0.0), 1.0);

    _isBeadPinnedRight = (center.x >= size.width / 2.0);
    self.beadView.isPinnedRight = _isBeadPinnedRight;
    [self saveBeadPosition];

    CGFloat targetX = _isBeadPinnedRight ? (size.width - beadW - edgeInset) : edgeInset;
    CGFloat targetY = clampedY - beadH / 2.0;

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.5 options:0 animations:^{
        weakSelf.beadView.frame = CGRectMake(targetX, targetY, beadW, beadH);
    } completion:^(BOOL finished) {
        [weakSelf resetInactivityTimer];
    }];
}

- (void)handleMaskTap {
    [self setDrawerOpen:NO animated:YES];
}

- (void)handleMaskPan:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self setDrawerOpen:NO animated:YES];
    }
}

- (void)setDrawerOpen:(BOOL)open animated:(BOOL)animated {
    if (_isDrawerOpen == open) return;
    _isDrawerOpen = open;
    [self resetInactivityTimer];

    if (open) {
        [self refreshAppList];
    }

    CGSize size = self.view.bounds.size;
    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGFloat safeTop = insets.top > 0 ? insets.top : 44.0;
    CGFloat safeBottom = insets.bottom > 0 ? insets.bottom : 34.0;
    // 轮盘模式：贴边全高画布，不再用居中玻璃抽屉
    BOOL isWheelMode = (LCSharedGridColumns() == 6);
    BOOL isListMode = (LCSharedGridColumns() == 1);
    CGFloat maxDrawerH = MAX(size.height - safeTop - safeBottom - 36.0, 240.0);
    CGFloat drawerH = isWheelMode ? MAX(size.height - safeTop - safeBottom, 320.0)
                                  : MIN(isListMode ? 404.0 : 368.0, maxDrawerH);
    CGFloat drawerY = isWheelMode ? safeTop
                                  : safeTop + (size.height - safeTop - safeBottom - drawerH) / 2.0;
    CGFloat drawerActualW = isWheelMode ? MIN(214.0, size.width - 16.0)
                                        : MIN(isListMode ? 260.0 : 296.0, size.width - 28.0);

    CGFloat drawerEdgeInset = isWheelMode ? 0.0 : 10.0;
    // 贴边轮盘本身有模糊带，背景不需要压那么黑
    self.dimmingMaskView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:(isWheelMode ? 0.16 : 0.40)];
    CGFloat openX = _isBeadPinnedRight ? (size.width - drawerActualW - drawerEdgeInset) : drawerEdgeInset;
    CGFloat beadCenterY = self.beadView.center.y;
    CGFloat drawerCenterY = drawerY + drawerH * 0.5;
    CGFloat morphDY = beadCenterY - drawerCenterY;
    CGFloat morphDX = _isBeadPinnedRight ? (drawerActualW * 0.50 + 10.0) : -(drawerActualW * 0.50 + 10.0);
    CGAffineTransform collapsedTransform = CGAffineTransformConcat(
        CGAffineTransformMakeScale(0.14, 0.20),
        CGAffineTransformMakeTranslation(morphDX, morphDY)
    );

    BOOL reduceMotion = UIAccessibilityIsReduceMotionEnabled();
    if (reduceMotion) collapsedTransform = CGAffineTransformIdentity;
    __weak typeof(self) weakSelf = self;
    if (open) {
        self.drawerView.transform = CGAffineTransformIdentity;
        self.drawerView.frame = CGRectMake(openX, drawerY, drawerActualW, drawerH);
        [self.drawerView layoutIfNeeded];
        self.drawerView.alpha = 0.0;
        self.drawerView.transform = collapsedTransform;
        [self.drawerView playEntranceWaveFromRight:_isBeadPinnedRight];

        NSTimeInterval dur = animated ? (reduceMotion ? 0.15 : 0.50) : 0.0;
        [UIView animateWithDuration:dur
                              delay:0
             usingSpringWithDamping:(reduceMotion ? 1.0 : 0.68)
              initialSpringVelocity:(reduceMotion ? 0.0 : 0.92)
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            weakSelf.dimmingMaskView.alpha = 1.0;
            weakSelf.drawerView.transform = CGAffineTransformIdentity;
            weakSelf.beadView.alpha = 0.0;
            weakSelf.beadView.transform = reduceMotion ? CGAffineTransformIdentity : CGAffineTransformMakeScale(1.55, 1.30);
        } completion:nil];

        [UIView animateWithDuration:(animated ? 0.18 : 0.0)
                              delay:0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut
                         animations:^{
            weakSelf.drawerView.alpha = 1.0;
        } completion:nil];
    } else {
        // 折叠收起：无回弹平滑加速吸入边缘，前半程保持可见以便看清缩放吸入轨迹，后半程干脆隐去
        NSTimeInterval collapseDur = animated ? (reduceMotion ? 0.15 : 0.28) : 0.0;
        [UIView animateWithDuration:collapseDur
                              delay:0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseIn
                         animations:^{
            weakSelf.dimmingMaskView.alpha = 0.0;
            weakSelf.drawerView.transform = collapsedTransform;
        } completion:^(BOOL finished) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf && !strongSelf.isDrawerOpen) {
                strongSelf.drawerView.alpha = 0.0;
                strongSelf.drawerView.transform = CGAffineTransformIdentity;
                strongSelf.drawerView.frame = CGRectMake(
                    strongSelf->_isBeadPinnedRight ? (size.width + 24.0) : (-drawerActualW - 24.0),
                    drawerY,
                    drawerActualW,
                    drawerH
                );
                [strongSelf resetInactivityTimer];
            }
        }];

        [UIView animateWithDuration:(animated ? 0.16 : 0.0)
                              delay:(animated ? 0.11 : 0.0)
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseIn
                         animations:^{
            weakSelf.drawerView.alpha = 0.0;
        } completion:nil];

        // 抽屉即将没入边缘时，液态边框弹性接住并回弹归位
        self.beadView.transform = CGAffineTransformMakeScale(1.38, 1.22);
        [UIView animateWithDuration:(animated ? 0.34 : 0.0)
                              delay:(animated ? 0.14 : 0.0)
             usingSpringWithDamping:0.62
              initialSpringVelocity:0.80
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            weakSelf.beadView.alpha = 1.0;
            weakSelf.beadView.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)refreshAppList {
    if (LCIsLiveContainerHostProcess()) {
        LCInstallMultitaskBlocklistHooksIfNeeded();
    }
    NSArray<LCSwitcherAppInfo *> *apps = [LCSwitcher scanInstalledApps];
    NSString *runningFolder = [LCSwitcher currentGuestFolderName];
    NSString *foregroundUUID = nil;
    NSMutableSet<NSString *> *runningUUIDs = [NSMutableSet set];
    if (gIsMultitaskHostMode) {
        id gnoix = LCGnoixBridge();
        if (gnoix) {
            @try {
                foregroundUUID = [gnoix valueForKey:@"focusedSessionUUID"];
                NSArray<NSString *> *uuids = [gnoix valueForKey:@"runningSessionUUIDs"];
                if ([uuids isKindOfClass:[NSArray class]]) {
                    [runningUUIDs addObjectsFromArray:uuids];
                }
            } @catch (__unused NSException *e) {}
        } else {
            UIViewController *topDVC = [self topmostVisibleDecoratedSceneVC];
            if (topDVC) {
                @try {
                    foregroundUUID = [topDVC valueForKey:@"dataUUID"];
                } @catch (__unused NSException *e) {}
            }
            Class mmCls = LCFindHostClass(@"MultitaskManager");
            SEL isUsingSel = NSSelectorFromString(@"isUsingWithContainer:");
            for (UIViewController *vc in [self allActiveDecoratedSceneVCs]) {
                @try {
                    NSString *uuid = [vc valueForKey:@"dataUUID"];
                    if (!uuid.length) continue;
                    BOOL usingNow = YES;
                    if (mmCls && [mmCls respondsToSelector:isUsingSel]) {
                        usingNow = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(mmCls, isUsingSel, uuid);
                    }
                    if (usingNow) {
                        [runningUUIDs addObject:uuid];
                    }
                } @catch (__unused NSException *e) {}
            }
        }
    }
    if (gIsMultitaskHostMode) {
        // 屏蔽应用不出现在多任务抽屉；正在运行的保留到关闭，避免窗口失联。
        // 单开模式回退到旧行为：仍显示全部应用。
        NSMutableArray<LCSwitcherAppInfo *> *visibleApps = [NSMutableArray arrayWithCapacity:apps.count];
        for (LCSwitcherAppInfo *candidate in apps) {
            if (LCIsFolderMultitaskBlocked(candidate.folderName) &&
                ![runningUUIDs containsObject:candidate.dataUUID ?: @""]) {
                continue;
            }
            [visibleApps addObject:candidate];
        }
        apps = visibleApps;
    }

    [self.drawerView setAutoRotateRowHidden:gIsMultitaskHostMode];
    [self.drawerView setAutoRotateEnabled:LCLoadForceAutoRotateForFolder(runningFolder)];
    CGFloat currentScale = LCLoadScreenScaleForFolder(runningFolder);
    if (gIsMultitaskHostMode) {
        id gnoix = LCGnoixBridge();
        if (gnoix) {
            @try { currentScale = (CGFloat)[[gnoix valueForKey:@"focusedScaleRatio"] doubleValue]; } @catch (__unused NSException *e) {}
        }
    }
    [self.drawerView setScreenScale:currentScale];
    [self.drawerView setPiPActive:[[LCPictureInPictureManager sharedManager] isPiPActive]];
    [self.drawerView setTrueFullscreenActive:[self isActiveMultitaskTrueFullscreen]];
    [self.drawerView reloadWithApps:apps runningFolder:runningFolder foregroundUUID:foregroundUUID runningUUIDs:runningUUIDs];
}

- (NSArray<UIViewController *> *)allActiveDecoratedSceneVCs {
    NSMutableArray<UIViewController *> *result = [NSMutableArray array];
    Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
    if (!dvcCls) return result;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            if (!win.rootViewController) continue;
            NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:win.rootViewController];
            while (q.count > 0) {
                UIViewController *vc = q.firstObject;
                [q removeObjectAtIndex:0];
                if ([vc isKindOfClass:dvcCls] && vc.view.superview != nil && vc.view.window != nil) {
                    [result addObject:vc];
                }
                if (vc.presentedViewController) [q addObject:vc.presentedViewController];
                [q addObjectsFromArray:vc.childViewControllers];
            }
        }
    }
    return result;
}

- (nullable UIViewController *)topmostVisibleDecoratedSceneVC {
    Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
        id dockMgr = [dockMgrCls valueForKey:@"shared"];
        @try {
            UIView *hostView = [dockMgr valueForKey:@"windowHostingView"];
            for (UIView *sub in [hostView.subviews reverseObjectEnumerator]) {
                if (sub.hidden || sub.alpha < 0.1) continue;
                UIResponder *r = sub.nextResponder;
                if ([r isKindOfClass:[UIViewController class]] && (!dvcCls || [r isKindOfClass:dvcCls])) {
                    return (UIViewController *)r;
                }
            }
        } @catch (__unused NSException *e) {}
    }
    for (UIViewController *vc in [[self allActiveDecoratedSceneVCs] reverseObjectEnumerator]) {
        if (!vc.view.hidden && vc.view.alpha > 0.1) return vc;
    }
    return nil;
}

- (void)closeAllMultitaskProcesses {
    if (!gIsMultitaskHostMode) {
        [LCSwitcher presentTransitionAndReturnHomeWithCompletion:nil];
        return;
    }
    // 先结束 PiP，避免子进程被终止后系统留下一个黑屏 PiP 浮窗
    LCStopHostMultitaskPiPIfNeeded();
    id gnoix = LCGnoixBridge();
    if (gnoix) {
        SEL termAllSel = NSSelectorFromString(@"terminateAllSessions");
        if ([gnoix respondsToSelector:termAllSel]) {
            ((void (*)(id, SEL))objc_msgSend)(gnoix, termAllSel);
            return;
        }
    }
    SEL closeSel = NSSelectorFromString(@"closeWindow");
    for (UIViewController *vc in [self allActiveDecoratedSceneVCs]) {
        if ([vc respondsToSelector:closeSel]) {
            [vc performSelector:closeSel];
        }
    }
}

- (void)closeMultitaskProcessForApp:(LCSwitcherAppInfo *)app {
    if (!gIsMultitaskHostMode || !app) return;
    NSString *targetUUID = app.dataUUID ?: @"";
    if (!targetUUID.length) {
        NSString *docs = [LCSwitcher realHostDocumentsDirectory];
        NSString *plistPath = [[docs stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:[app.folderName stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        id infoObj = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        NSDictionary *info = [infoObj isKindOfClass:[NSDictionary class]] ? infoObj : nil;
        targetUUID = info[@"LCDataUUID"] ?: @"";
    }
    __weak typeof(self) weakSelf = self;
    id gnoix = LCGnoixBridge();
    if (gnoix && targetUUID.length) {
        SEL termSel = NSSelectorFromString(@"terminateSessionWithDataUUID:");
        if ([gnoix respondsToSelector:termSel]) {
            ((void (*)(id, SEL, NSString *))objc_msgSend)(gnoix, termSel, targetUUID);
            // 终止成功后也要刷新抽屉，否则已关闭的卡片会一直留在列表里
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [weakSelf refreshAppList];
            });
            return;
        }
    }
    SEL closeSel = NSSelectorFromString(@"closeWindow");
    for (UIViewController *vc in [self allActiveDecoratedSceneVCs]) {
        @try {
            NSString *uuid = [vc valueForKey:@"dataUUID"];
            if (targetUUID.length && [uuid isEqualToString:targetUUID]) {
                if ([vc respondsToSelector:closeSel]) {
                    [vc performSelector:closeSel];
                }
                break;
            }
        } @catch (__unused NSException *e) {}
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshAppList];
    });
}

- (BOOL)isActiveMultitaskTrueFullscreen {
    if (!gIsMultitaskHostMode) return NO;
    id gnoix = LCGnoixBridge();
    if (gnoix) {
        @try { return [[gnoix valueForKey:@"isFocusedMaximized"] boolValue]; } @catch (__unused NSException *e) {}
    }
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
        id dockMgr = [dockMgrCls valueForKey:@"shared"];
        @try {
            return [[dockMgr valueForKey:@"isCollapsed"] boolValue];
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

- (BOOL)toggleActiveMultitaskTrueFullscreen {
    if (!gIsMultitaskHostMode) return NO;
    id gnoix = LCGnoixBridge();
    if (gnoix) {
        SEL toggleSel = NSSelectorFromString(@"toggleFocusedFullscreen");
        if ([gnoix respondsToSelector:toggleSel]) {
            ((void (*)(id, SEL))objc_msgSend)(gnoix, toggleSel);
            BOOL nowMax = NO;
            @try { nowMax = [[gnoix valueForKey:@"isFocusedMaximized"] boolValue]; } @catch (__unused NSException *e) {}
            LCSavePersistedMultitaskFullscreen(nowMax);
            gLCFullscreenSyncAt = [NSDate date].timeIntervalSince1970;
            return nowMax;
        }
    }
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    if (!dockMgrCls || ![dockMgrCls respondsToSelector:@selector(shared)]) return NO;
    id dockMgr = [dockMgrCls valueForKey:@"shared"];
    if (!dockMgr) return NO;

    BOOL wasCollapsed = NO;
    @try {
        wasCollapsed = [[dockMgr valueForKey:@"isCollapsed"] boolValue];
    } @catch (__unused NSException *e) {}

    BOOL targetCollapsed = !wasCollapsed;
    NSArray<UIViewController *> *allDVCs = [self allActiveDecoratedSceneVCs];
    if (targetCollapsed) {
        // 对所有已启动子进程统一最大化，确保 LC 在 isCollapsed && isMaximized 下对全部子进程隐藏顶栏并铺满全屏
        for (UIViewController *dvc in allDVCs) {
            @try {
                BOOL isMax = [[dvc valueForKey:@"isMaximized"] boolValue];
                if (!isMax && [dvc respondsToSelector:NSSelectorFromString(@"maximizeWindow")]) {
                    [dvc performSelector:NSSelectorFromString(@"maximizeWindow")];
                }
            } @catch (__unused NSException *e) {}
        }
    }

    LCSavePersistedMultitaskFullscreen(targetCollapsed);
    gLCFullscreenSyncAt = [NSDate date].timeIntervalSince1970;

    SEL toggleSel = NSSelectorFromString(@"toggleDockCollapse");
    if ([dockMgr respondsToSelector:toggleSel]) {
        [dockMgr performSelector:toggleSel];
        // 确保原版 Dock 在 updateDockFrame 后仍保持隐藏，并同步刷新所有子进程约束
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LCHideLCMultitaskDockWindow(dockMgr);
            SEL updateVertSel = NSSelectorFromString(@"updateVerticalConstraints");
            for (UIViewController *dvc in [self allActiveDecoratedSceneVCs]) {
                if ([dvc respondsToSelector:updateVertSel]) {
                    [dvc performSelector:updateVertSel];
                }
            }
        });
    }
    return targetCollapsed;
}

- (void)handleAppSelected:(LCSwitcherAppInfo *)app {
    if (gIsMultitaskHostMode && LCIsFolderMultitaskBlocked(app.folderName)) {
        [self setDrawerOpen:NO animated:YES];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已屏蔽多任务"
                                                                       message:@"该应用已被加入多任务屏蔽列表。请从 LiveContainer 主列表单开启动，或在设置 → 多任务屏蔽中移出。"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        UIViewController *presenter = LCTopMostPresenterViewController();
        [presenter presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (!gIsMultitaskHostMode) {
        NSString *runningFolder = [LCSwitcher currentGuestFolderName];
        if (runningFolder.length && [app.folderName isEqualToString:runningFolder]) {
            UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [feedback impactOccurred];
            [self setDrawerOpen:NO animated:YES];
            return;
        }
    }

    [self setDrawerOpen:NO animated:YES];
    [LCSwitcher presentTransitionAndSwitchToApp:app completion:nil];
}

- (void)resetInactivityTimer {
    [_inactivityTimer invalidate];
    _inactivityTimer = nil;


    if (!self.isDrawerOpen) {
        [UIView animateWithDuration:0.2 animations:^{
            self.beadView.alpha = 1.0;
        }];
    }

    __weak typeof(self) weakSelf = self;
    _inactivityTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:NO block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.isDrawerOpen) return;
        [UIView animateWithDuration:0.35 animations:^{
            strongSelf.beadView.alpha = strongSelf->_sharedCollapsedOpacity;
        }];
    }];
}

@end

// MARK: - 宿主窗口直挂透传容器视图 (多任务宿主模式专用，绝不新建 UIWindow 抢占 keyWindow / rootVC)

@interface LCSwitcherPassthroughView : UIView
@property (nonatomic, weak, nullable) LCSwitcherOverlayController *overlayController;
@end

@implementation LCSwitcherPassthroughView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01 || !self.window || !self.overlayController) return nil;
    CGPoint winPoint = [self convertPoint:point toView:self.window];
    return [self.overlayController resolveHitTestAtPoint:winPoint inWindow:self.window withEvent:event];
}

@end

// MARK: - LCSwitcher 核心中枢实现

@interface LCSwitcher ()
@property (nonatomic, strong, nullable) LCSwitcherOverlayWindow *overlayWindow;
@property (nonatomic, strong, nullable) LCSwitcherPassthroughView *hostOverlayView;
@property (nonatomic, strong) LCSwitcherOverlayController *overlayController;
@property (nonatomic, assign) BOOL isSetup;
@end

@implementation LCSwitcher

+ (instancetype)sharedManager {
    static LCSwitcher *s_instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_instance = [[LCSwitcher alloc] init];
    });
    return s_instance;
}

+ (void)presentSettingsFromTopViewController {
    LCPresentBeadSettingsSheet();
}

// MARK: - 生命周期安装与门禁检查

+ (void)setupIfNeeded {
    // 门禁 1：绝不在多任务子进程扩展 (.appex) 中运行
    if (LCIsMultitaskExtensionProcess()) return;

    // 单开模式完全交还给 LC 和 App：不挂微珠/抽屉，也不改旋转、缩放、全屏。
    // 插件只在宿主多任务模式下接管。
    if ([self isContainerGuestRunning]) return;
    // 常驻显示打开时，即使还没进过多任务（gIsMultitaskHostMode == NO）也要挂载微珠，
    // 否则必须点开一个应用再关掉，覆盖层才会被创建。
    if (!gIsMultitaskHostMode && !LCSharedBeadAlwaysVisible()) return;

    // 门禁 3：遵循用户单任务快捷切换开关设置 (默认开启)
    id enabledVal = [[NSUserDefaults standardUserDefaults] objectForKey:@"GnoixContainer_SingleTaskQuickSwitcher"];
    if (enabledVal && ![enabledVal boolValue]) return;

    if (!gIsMultitaskHostMode) {
        // 这里只为「常驻显示」挂微珠：没有运行中的应用，不装旋转/缩放 Hook，
        // 直接创建覆盖层，免得冷启动要等一次多任务往返。
        dispatch_async(dispatch_get_main_queue(), ^{
            [[self sharedManager] performSetup];
        });
        return;
    }

    // 仅在单任务模式下安装旋转/窗口缩放 Hook（多任务宿主模式绝不干涉 LC 自身窗口与方向）
    if (!gIsMultitaskHostMode) {
        NSString *runningFolder = [self currentGuestFolderName];
        gForceAutoRotateEnabled = LCLoadForceAutoRotateForFolder(runningFolder);
        LCInstallOrientationHooksIfNeeded();
        if (gForceAutoRotateEnabled) {
            LCRefreshInterfaceOrientationsNow();
        }

        gScreenScale = LCLoadScreenScaleForFolder(runningFolder);
        LCInstallScaleHooksIfNeeded();
        if (fabs(gScreenScale - 1.0) >= 0.01) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCApplyScreenScaleNow();
            });
        }
    }

    // 宿主多任务模式下立即挂载，单任务模式下轻量延时 0.2 秒极速挂载微珠
    if (gIsMultitaskHostMode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[self sharedManager] performSetup];
        });
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[self sharedManager] performSetup];
        });
    }
}

- (void)performSetup {
    if (self.isSetup) {
        [self ensureWindowAttached];
        return;
    }

    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            if (s.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)s;
                break;
            }
            if (!scene) {
                scene = (UIWindowScene *)s;
            }
        }
    }

    if (!scene) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf performSetup];
        });
        return;
    }

    // 多任务宿主模式：直接作为 subview 挂载在最高层非系统窗口顶层（Gnoix 优先挂载在 GnoixPassthroughOverlayWindow 之上，LC 挂载在 keyWindow 之上）
    if (gIsMultitaskHostMode) {
        UIWindow *hostWin = nil;
        UIWindow *gnoixOverlayWin = nil;
        for (UIWindow *w in scene.windows) {
            if (w.hidden || !w.rootViewController) continue;
            NSString *wCls = NSStringFromClass([w class]);
            if ([wCls containsString:@"Keyboard"] || [wCls containsString:@"TextEffects"] || [wCls containsString:@"StatusBar"]) continue;
            if ([wCls containsString:@"GnoixPassthroughOverlayWindow"]) {
                gnoixOverlayWin = w;
                break;
            }
            if (w.isKeyWindow) { hostWin = w; }
            if (!hostWin) hostWin = w;
        }
        if (gnoixOverlayWin) hostWin = gnoixOverlayWin;
        if (!hostWin) return;

        LCSwitcherOverlayController *controller = [[LCSwitcherOverlayController alloc] init];
        LCSwitcherPassthroughView *container = [[LCSwitcherPassthroughView alloc] initWithFrame:hostWin.bounds];
        container.backgroundColor = [UIColor clearColor];
        container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        container.overlayController = controller;

        controller.view.frame = container.bounds;
        controller.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [container addSubview:controller.view];
        [hostWin addSubview:container];
        [hostWin bringSubviewToFront:container];

        self.hostOverlayView = container;
        self.overlayController = controller;
        self.isSetup = YES;
        return;
    }

    LCSwitcherOverlayWindow *window = [[LCSwitcherOverlayWindow alloc] initWithWindowScene:scene];
    window.windowLevel = UIWindowLevelStatusBar + 120.0;
    window.backgroundColor = [UIColor clearColor];

    LCSwitcherOverlayController *controller = [[LCSwitcherOverlayController alloc] init];
    window.overlayController = controller;
    window.rootViewController = controller;
    window.hidden = NO;

    self.overlayWindow = window;
    self.overlayController = controller;
    self.isSetup = YES;

    NSLog(@"[LCSwitcher] ⚡ 单任务侧边快速切换微珠已就绪挂载 (Scene: %@)", scene);
}

- (void)ensureWindowAttached {
    if (self.hostOverlayView) {
        UIWindow *targetWin = nil;
        for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
            if (![s isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows) {
                if (w.hidden || !w.rootViewController) continue;
                if ([NSStringFromClass([w class]) containsString:@"GnoixPassthroughOverlayWindow"]) {
                    targetWin = w;
                    break;
                }
            }
            if (targetWin) break;
        }
        if (targetWin && self.hostOverlayView.superview != targetWin) {
            [self.hostOverlayView removeFromSuperview];
            self.hostOverlayView.frame = targetWin.bounds;
            [targetWin addSubview:self.hostOverlayView];
        }
        self.hostOverlayView.hidden = NO;
        if (self.hostOverlayView.superview) {
            self.hostOverlayView.frame = self.hostOverlayView.superview.bounds;
            [self.hostOverlayView.superview bringSubviewToFront:self.hostOverlayView];
        }
        return;
    }
    if (!self.overlayWindow) return;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) {
            if (self.overlayWindow.windowScene != s) {
                self.overlayWindow.windowScene = (UIWindowScene *)s;
            }
            break;
        }
    }
    self.overlayWindow.hidden = NO;
}

// MARK: - 扫描已安装沙盒应用

+ (NSArray<LCSwitcherAppInfo *> *)scanInstalledApps {
    NSString *docs = [self realHostDocumentsDirectory];
    if (!docs.length) return @[];

    NSString *appsDir = [docs stringByAppendingPathComponent:@"Applications"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:appsDir error:nil];
    if (!items.count) return @[];

    NSMutableArray<LCSwitcherAppInfo *> *results = [NSMutableArray array];

    for (NSString *item in items) {
        NSString *fullPath = [appsDir stringByAppendingPathComponent:item];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:fullPath isDirectory:&isDir] || !isDir) {
            continue;
        }
        if (![item hasSuffix:@".app"]) {
            continue;
        }

        NSString *infoPlistPath = [fullPath stringByAppendingPathComponent:@"Info.plist"];
        NSString *lcAppInfoPath = [fullPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
        if (![fm fileExistsAtPath:infoPlistPath]) continue;

        // plist 根对象不一定是字典（损坏 / 被其它工具改写），直接下标会 unrecognized selector 崩溃
        id plistObj = [NSDictionary dictionaryWithContentsOfFile:infoPlistPath];
        if (![plistObj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *plist = plistObj;
        id lcInfoObj = [NSDictionary dictionaryWithContentsOfFile:lcAppInfoPath];
        NSDictionary *lcInfo = [lcInfoObj isKindOfClass:[NSDictionary class]] ? lcInfoObj : @{};

        // LiveContainer/Gnoix 的「隐藏应用」开关写在 LCAppInfo.plist 的 isHidden。
        // 这里只记录标记，是否显示交由抽屉处理：关闭「显示隐藏应用」时，
        // 仍需保留正在运行的隐藏应用，否则切走后无法再切回来。
        BOOL isHiddenApp = [lcInfo[@"isHidden"] boolValue];

        NSString *name = plist[@"CFBundleDisplayName"] ?: plist[@"CFBundleName"] ?: [item stringByReplacingOccurrencesOfString:@".app" withString:@""];
        NSString *bundleId = plist[@"CFBundleIdentifier"] ?: @"";
        NSString *version = plist[@"CFBundleShortVersionString"] ?: @"";
        NSString *dataUUID = lcInfo[@"LCDataUUID"] ?: @"";
        BOOL isJIT = [lcInfo[@"isJITNeeded"] boolValue] || [lcInfo[@"isJITEnabled"] boolValue];

        UIImage *icon = [self extractAppIconFromAppPath:fullPath plist:plist];

        LCSwitcherAppInfo *info = [[LCSwitcherAppInfo alloc] initWithName:name
                                                                   folderName:item
                                                                     bundleId:bundleId
                                                                      version:version
                                                                     dataUUID:dataUUID
                                                                      appPath:fullPath
                                                                         icon:icon
                                                                 isJITEnabled:isJIT];
        info.isHidden = isHiddenApp;
        [results addObject:info];
    }

    [results sortUsingComparator:^NSComparisonResult(LCSwitcherAppInfo *obj1, LCSwitcherAppInfo *obj2) {
        return [obj1.name localizedStandardCompare:obj2.name];
    }];

    return results;
}

+ (nullable UIImage *)extractAppIconFromAppPath:(NSString *)appPath plist:(NSDictionary *)plist {
    if (!appPath.length) return nil;

    static NSCache<NSString *, UIImage *> *s_tweakIconCache = nil;
    static dispatch_once_t cacheOnce;
    dispatch_once(&cacheOnce, ^{
        s_tweakIconCache = [[NSCache alloc] init];
        s_tweakIconCache.countLimit = 256;
    });

    UIImage *cached = [s_tweakIconCache objectForKey:appPath];
    if (cached) return cached;

    NSURL *bundleURL = [NSURL fileURLWithPath:appPath];

    // 阶段 0: 优先委托宿主引擎 LCMachOHelper (若当前进程已载入 Gnoix 底层)
    Class machOHelper = NSClassFromString(@"LCMachOHelper");
    SEL helperSel = NSSelectorFromString(@"extractAppIconForBundleURL:");
    if (machOHelper && [machOHelper respondsToSelector:helperSel]) {
        @try {
            typedef UIImage * (*HelperFunc)(id, SEL, NSURL *);
            Method m = class_getClassMethod(machOHelper, helperSel);
            if (m) {
                HelperFunc fn = (HelperFunc)method_getImplementation(m);
                UIImage *icon = fn(machOHelper, helperSel, bundleURL);
                if (icon && icon.size.width > 0) {
                    [s_tweakIconCache setObject:icon forKey:appPath];
                    return icon;
                }
            }
        } @catch (NSException *e) {}
    }

    // 阶段 1: 尝试 LiveContainer 原生 +[UIImage(LiveContainer) generateIconForBundleURL:style:hasBorder:]
    static dispatch_once_t fwLoadOnce;
    dispatch_once(&fwLoadOnce, ^{
        NSBundle *mainBundle = [NSBundle mainBundle];
        NSURL *fwURL = [mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:fwURL.path]) {
            fwURL = [mainBundle.privateFrameworksURL URLByAppendingPathComponent:@"LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
        }
        if (fwURL && [[NSFileManager defaultManager] fileExistsAtPath:fwURL.path]) {
            dlopen(fwURL.path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        } else {
            const char *execName = _dyld_get_image_name(0);
            if (execName) {
                NSString *bundleDir = [[NSString stringWithUTF8String:execName] stringByDeletingLastPathComponent];
                NSString *fwPath = [bundleDir stringByAppendingPathComponent:@"Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
                if ([[NSFileManager defaultManager] fileExistsAtPath:fwPath]) {
                    dlopen(fwPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
                }
            }
        }
    });

    SEL lcSel = NSSelectorFromString(@"generateIconForBundleURL:style:hasBorder:");
    if ([UIImage respondsToSelector:lcSel]) {
        @try {
            typedef UIImage * (*LCGenIconFunc)(id, SEL, NSURL *, NSInteger, BOOL);
            Method method = class_getClassMethod([UIImage class], lcSel);
            if (method) {
                LCGenIconFunc func = (LCGenIconFunc)method_getImplementation(method);
                UIImage *icon = func([UIImage class], lcSel, bundleURL, 0, YES);
                if (icon && icon.size.width > 0) {
                    [s_tweakIconCache setObject:icon forKey:appPath];
                    return icon;
                }
            }
        } @catch (NSException *e) {}
    }

    // 阶段 2: 尝试系统私有框架 IconServices.framework
    static dispatch_once_t isToken;
    static BOOL isAvailable = NO;
    dispatch_once(&isToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW);
        if (h) isAvailable = YES;
    });

    if (isAvailable) {
        Class ISBundleIconCls = NSClassFromString(@"ISBundleIcon");
        Class ISImageDescriptorCls = NSClassFromString(@"ISImageDescriptor");
        Class ISGenRequestCls = NSClassFromString(@"ISGenerationRequest");
        if (ISBundleIconCls && ISImageDescriptorCls && ISGenRequestCls) {
            @try {
                id bundleIcon = [[ISBundleIconCls alloc] performSelector:NSSelectorFromString(@"initWithBundleURL:") withObject:bundleURL];
                id descriptor = [ISImageDescriptorCls performSelector:NSSelectorFromString(@"imageDescriptorNamed:") withObject:@"com.apple.IconServices.ImageDescriptor.HomeScreen"];
                if (bundleIcon && descriptor) {
                    CGFloat scale = [UIScreen mainScreen].scale;
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setScale:")]) {
                        ((void (*)(id, SEL, CGFloat))objc_msgSend)(descriptor, NSSelectorFromString(@"setScale:"), scale);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setAppearance:")]) {
                        ((void (*)(id, SEL, NSInteger))objc_msgSend)(descriptor, NSSelectorFromString(@"setAppearance:"), 0);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setDrawBorder:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(descriptor, NSSelectorFromString(@"setDrawBorder:"), YES);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setShouldApplyMask:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(descriptor, NSSelectorFromString(@"setShouldApplyMask:"), YES);
                    }
                    id request = [[ISGenRequestCls alloc] init];
                    if ([request respondsToSelector:NSSelectorFromString(@"setIcon:")]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(request, NSSelectorFromString(@"setIcon:"), bundleIcon);
                    }
                    if ([request respondsToSelector:NSSelectorFromString(@"setImageDescriptor:")]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(request, NSSelectorFromString(@"setImageDescriptor:"), descriptor);
                    }
                    if ([request respondsToSelector:NSSelectorFromString(@"setIgnoreCache:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(request, NSSelectorFromString(@"setIgnoreCache:"), YES);
                    }
                    if ([request respondsToSelector:NSSelectorFromString(@"generateImageReturningRecordIdentifiers:")]) {
                        id isImage = ((id (*)(id, SEL, id))objc_msgSend)(request, NSSelectorFromString(@"generateImageReturningRecordIdentifiers:"), nil);
                        if (isImage && [isImage respondsToSelector:NSSelectorFromString(@"CGImage")]) {
                            CGImageRef cgImage = ((CGImageRef (*)(id, SEL))objc_msgSend)(isImage, NSSelectorFromString(@"CGImage"));
                            if (cgImage) {
                                UIImage *icon = [UIImage imageWithCGImage:cgImage scale:scale orientation:UIImageOrientationUp];
                                if (icon && icon.size.width > 0) {
                                    [s_tweakIconCache setObject:icon forKey:appPath];
                                    return icon;
                                }
                            }
                        }
                    }
                }
            } @catch (NSException *e) {}
        }
    }

    // 阶段 3: 提取候选图标名列表
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    id iconsDict = plist[@"CFBundleIcons"];
    if ([iconsDict isKindOfClass:[NSDictionary class]]) {
        id primary = iconsDict[@"CFBundlePrimaryIcon"];
        if ([primary isKindOfClass:[NSDictionary class]]) {
            NSArray *files = primary[@"CFBundleIconFiles"];
            if ([files isKindOfClass:[NSArray class]]) {
                for (id f in [files reverseObjectEnumerator]) {
                    if ([f isKindOfClass:[NSString class]] && [f length] > 0) [candidates addObject:f];
                }
            }
            id iconName = primary[@"CFBundleIconName"];
            if ([iconName isKindOfClass:[NSString class]] && [iconName length] > 0) [candidates addObject:iconName];
        }
    }
    id ipadIcons = plist[@"CFBundleIcons~ipad"];
    if ([ipadIcons isKindOfClass:[NSDictionary class]]) {
        id primary = ipadIcons[@"CFBundlePrimaryIcon"];
        if ([primary isKindOfClass:[NSDictionary class]]) {
            NSArray *files = primary[@"CFBundleIconFiles"];
            if ([files isKindOfClass:[NSArray class]]) {
                for (id f in [files reverseObjectEnumerator]) {
                    if ([f isKindOfClass:[NSString class]] && [f length] > 0) [candidates addObject:f];
                }
            }
            id iconName = primary[@"CFBundleIconName"];
            if ([iconName isKindOfClass:[NSString class]] && [iconName length] > 0) [candidates addObject:iconName];
        }
    }
    id iconFile = plist[@"CFBundleIconFile"];
    if ([iconFile isKindOfClass:[NSString class]] && [iconFile length] > 0) [candidates addObject:iconFile];
    id iconFiles = plist[@"CFBundleIconFiles"];
    if ([iconFiles isKindOfClass:[NSArray class]]) {
        for (id f in [iconFiles reverseObjectEnumerator]) {
            if ([f isKindOfClass:[NSString class]] && [f length] > 0) [candidates addObject:f];
        }
    }
    [candidates addObjectsFromArray:@[@"AppIcon60x60", @"AppIcon76x76", @"AppIcon", @"icon", @"Icon"]];

    // 阶段 4: 从客态 NSBundle 解压提取 Assets.car (支持 Lanerc/Flutter/现代 Xcode 打包)
    NSBundle *guestBundle = [NSBundle bundleWithPath:appPath];
    if (guestBundle) {
        for (NSString *name in candidates) {
            UIImage *img = [UIImage imageNamed:name inBundle:guestBundle compatibleWithTraitCollection:nil];
            if (img && img.size.width > 0) {
                [s_tweakIconCache setObject:img forKey:appPath];
                return img;
            }
        }
    }

    // 阶段 5: 磁盘文件精准与多倍率扫描
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = @[@"@3x.png", @"@2x.png", @".png", @""];
    for (NSString *base in candidates) {
        for (NSString *sfx in suffixes) {
            NSString *fullName = [base hasSuffix:@".png"] ? base : [base stringByAppendingString:sfx];
            NSString *fullFilePath = [appPath stringByAppendingPathComponent:fullName];
            if ([fm fileExistsAtPath:fullFilePath]) {
                UIImage *img = [UIImage imageWithContentsOfFile:fullFilePath];
                if (img && img.size.width > 0) {
                    [s_tweakIconCache setObject:img forKey:appPath];
                    return img;
                }
            }
        }
    }

    // 阶段 6: 磁盘文件模糊枚举兜底 (按体积降序)
    NSArray<NSString *> *subpaths = [fm contentsOfDirectoryAtPath:appPath error:nil];
    if (subpaths) {
        NSMutableArray<NSString *> *fuzzyCandidates = [NSMutableArray array];
        for (NSString *sub in subpaths) {
            NSString *lower = [sub lowercaseString];
            if ([lower containsString:@"icon"] && [lower hasSuffix:@".png"]) {
                [fuzzyCandidates addObject:sub];
            } else if ([lower isEqualToString:@"itunesartwork"] || [lower isEqualToString:@"itunesartwork@2x"]) {
                [fuzzyCandidates addObject:sub];
            }
        }
        [fuzzyCandidates sortUsingComparator:^NSComparisonResult(NSString *f1, NSString *f2) {
            NSString *p1 = [appPath stringByAppendingPathComponent:f1];
            NSString *p2 = [appPath stringByAppendingPathComponent:f2];
            NSDictionary *a1 = [fm attributesOfItemAtPath:p1 error:nil];
            NSDictionary *a2 = [fm attributesOfItemAtPath:p2 error:nil];
            NSNumber *s1 = a1[NSFileSize] ?: @0;
            NSNumber *s2 = a2[NSFileSize] ?: @0;
            return [s2 compare:s1];
        }];
        for (NSString *cand in fuzzyCandidates) {
            NSString *candPath = [appPath stringByAppendingPathComponent:cand];
            UIImage *img = [UIImage imageWithContentsOfFile:candPath];
            if (img && img.size.width > 0) {
                [s_tweakIconCache setObject:img forKey:appPath];
                return img;
            }
        }
    }

    return nil;
}

// MARK: - 平滑无缝切入其他沙盒应用

+ (void)presentTransitionAndSwitchToApp:(LCSwitcherAppInfo *)app completion:(nullable void (^)(BOOL finished))completion {
    [self setupIfNeeded];

    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleRigid];
    [feedback impactOccurred];

    if (gIsMultitaskHostMode) {
        id gnoix = LCGnoixBridge();
        if (gnoix) {
            SEL launchSel = NSSelectorFromString(@"launchOrToggleAppWithFolderName:dataUUID:");
            if ([gnoix respondsToSelector:launchSel]) {
                ((void (*)(id, SEL, NSString *, NSString *))objc_msgSend)(gnoix, launchSel, app.folderName ?: @"", app.dataUUID ?: @"");
                if (completion) completion(YES);
                return;
            }
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *docs = [self realHostDocumentsDirectory];
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *appsDir = docs.length ? [docs stringByAppendingPathComponent:@"Applications"] : @"";
            NSString *resolvedFolder = app.folderName ?: @"";
            NSString *appPath = appsDir.length ? [appsDir stringByAppendingPathComponent:resolvedFolder] : @"";
            if (appPath.length && ![fm fileExistsAtPath:appPath] && [fm fileExistsAtPath:[appPath stringByAppendingString:@".app"]]) {
                appPath = [appPath stringByAppendingString:@".app"];
                resolvedFolder = [resolvedFolder stringByAppendingString:@".app"];
            }
            NSString *finalUUID = app.dataUUID ?: @"";
            if (!finalUUID.length && appPath.length) {
                NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:[appPath stringByAppendingPathComponent:@"LCAppInfo.plist"]];
                finalUUID = lcInfo[@"LCDataUUID"] ?: @"";
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(YES);
                // 1. 若多任务舞台中已存在该应用窗口，完整恢复（含 alpha/transform/PiP）并置顶
                Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
                if (dvcCls && finalUUID.length) {
                    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                            if (!win.rootViewController) continue;
                            NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:win.rootViewController];
                            while (q.count > 0) {
                                UIViewController *vc = q.firstObject;
                                [q removeObjectAtIndex:0];
                                if ([vc isKindOfClass:dvcCls] && vc.view.superview != nil && vc.view.window != nil) {
                                    @try {
                                        NSString *uuid = [vc valueForKey:@"dataUUID"];
                                        BOOL stillUsing = YES;
                                        Class mmCls = LCFindHostClass(@"MultitaskManager");
                                        SEL isUsingSel = NSSelectorFromString(@"isUsingWithContainer:");
                                        if (mmCls && [mmCls respondsToSelector:isUsingSel]) {
                                            stillUsing = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(mmCls, isUsingSel, finalUUID);
                                        }
                                        if (stillUsing && [uuid isEqualToString:finalUUID]) {
                                            BOOL isCurrentlyVisible = (!vc.view.hidden && vc.view.alpha > 0.1);
                                            BOOL isTopmostVisible = NO;
                                            if (isCurrentlyVisible && vc.view.superview) {
                                                for (UIView *sib in [vc.view.superview.subviews reverseObjectEnumerator]) {
                                                    if (sib.hidden || sib.alpha < 0.1) continue;
                                                    isTopmostVisible = (sib == vc.view);
                                                    break;
                                                }
                                            }
                                            if (isCurrentlyVisible && isTopmostVisible) {
                                                // 已在最前台：点击切换到后台（最小化）
                                                SEL minSel = NSSelectorFromString(@"minimizeWindow");
                                                if ([vc respondsToSelector:minSel]) {
                                                    [vc performSelector:minSel];
                                                } else {
                                                    vc.view.hidden = YES;
                                                }
                                                return;
                                            }
                                            // 在后台或被遮挡：点击切回前台并置顶
                                            Class pipCls = LCFindHostClass(@"PiPManager");
                                            if (pipCls && [pipCls respondsToSelector:@selector(shared)]) {
                                                id pipMgr = [pipCls valueForKey:@"shared"];
                                                SEL isPiPDecSel = NSSelectorFromString(@"isPiPWithDecoratedVC:");
                                                if ([pipMgr respondsToSelector:isPiPDecSel]) {
                                                    BOOL inPiP = ((BOOL (*)(id, SEL, id))objc_msgSend)(pipMgr, isPiPDecSel, vc);
                                                    if (inPiP) [pipMgr performSelector:NSSelectorFromString(@"stopPiP")];
                                                }
                                            }
                                            vc.view.hidden = NO;
                                            vc.view.alpha = 1.0;
                                            vc.view.transform = CGAffineTransformIdentity;
                                            [vc.view.superview bringSubviewToFront:vc.view];
                                            [[LCSwitcher sharedManager] ensureWindowAttached];
                                            return;
                                        }
                                    } @catch (__unused NSException *e) {}
                                }
                                if (vc.presentedViewController) [q addObject:vc.presentedViewController];
                                [q addObjectsFromArray:vc.childViewControllers];
                            }
                        }
                    }
                }
                // 2. 未打开则先写入 selected / selectedContainer，再直接调用原版 LCUtils.launchMultitaskGuestApp:completionHandler:
                NSString *requestID = [NSUUID UUID].UUIDString;
                [self syncLaunchSelectionToHost:resolvedFolder dataUUID:finalUUID requestID:requestID isJIT:app.isJITEnabled];
                Class lcUtilsCls = LCFindHostClass(@"LCUtils");
                SEL launchSel = NSSelectorFromString(@"launchMultitaskGuestApp:completionHandler:");
                if (lcUtilsCls && [lcUtilsCls respondsToSelector:launchSel]) {
                    void (^cb)(NSNumber *, NSError *) = ^(NSNumber *pid, NSError *error) {
                        if (error) {
                            NSLog(@"[LCSwitcher] ⚠️ 多任务启动失败: %@", error.localizedDescription);
                        }
                    };
                    ((void (*)(id, SEL, NSString *, id))objc_msgSend)(lcUtilsCls, launchSel, app.name ?: resolvedFolder, cb);
                    return;
                }
                NSString *encodedFolder = LCPercentEncodeQueryValue(resolvedFolder);
                NSString *urlStr = [NSString stringWithFormat:@"livecontainer://livecontainer-launch?bundle-name=%@", encodedFolder];
                NSURL *url = [NSURL URLWithString:urlStr];
                if (url) {
                    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
                }
            });
        });
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *docs = [self realHostDocumentsDirectory];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *appsDir = docs.length ? [docs stringByAppendingPathComponent:@"Applications"] : @"";
        NSString *appPath = appsDir.length ? [appsDir stringByAppendingPathComponent:app.folderName] : @"";
        NSString *resolvedFolder = app.folderName;

        if (appPath.length && ![fm fileExistsAtPath:appPath] && [fm fileExistsAtPath:[appPath stringByAppendingString:@".app"]]) {
            appPath = [appPath stringByAppendingString:@".app"];
            resolvedFolder = [resolvedFolder stringByAppendingString:@".app"];
        }

        // 目标目录必须真实存在：列表可能是旧的，应用被删除/改名后再点，
        // 旧逻辑仍会写凭据并 SIGKILL 自杀，表现为“一点就闪退且没切过去”。
        BOOL appIsDir = NO;
        BOOL appExists = appPath.length > 0 && [fm fileExistsAtPath:appPath isDirectory:&appIsDir] && appIsDir;
        if (!appExists) {
            NSLog(@"[LCSwitcher] ⚠️ 目标应用目录不存在，已取消切换: folder=%@ path=%@", app.folderName, appPath);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(NO);
            });
            return;
        }

        NSString *finalUUID = app.dataUUID;
        if (!finalUUID.length && appPath.length) {
            NSString *lcAppInfoPath = [appPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
            id lcInfoObj = [NSDictionary dictionaryWithContentsOfFile:lcAppInfoPath];
            NSDictionary *lcInfo = [lcInfoObj isKindOfClass:[NSDictionary class]] ? lcInfoObj : nil;
            finalUUID = lcInfo[@"LCDataUUID"] ?: @"";
        }
        if (!finalUUID.length) {
            finalUUID = [NSUUID UUID].UUIDString;
            if (appPath.length) {
                NSString *lcAppInfoPath = [appPath stringByAppendingPathComponent:@"LCAppInfo.plist"];
                NSMutableDictionary *mutableLCInfo = [NSMutableDictionary dictionaryWithContentsOfFile:lcAppInfoPath] ?: [NSMutableDictionary dictionary];
                mutableLCInfo[@"LCDataUUID"] = finalUUID;
                [mutableLCInfo writeToFile:lcAppInfoPath atomically:YES];
            }
        }

        // 预先确保目标独立沙盒应用数据目录结构完整
        if (docs.length) {
            NSString *dataRoot = [[docs stringByAppendingPathComponent:@"Data/Application"] stringByAppendingPathComponent:finalUUID];
            [fm createDirectoryAtPath:dataRoot withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:[dataRoot stringByAppendingPathComponent:@"Documents"] withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:[dataRoot stringByAppendingPathComponent:@"Library/Preferences"] withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:[dataRoot stringByAppendingPathComponent:@"tmp"] withIntermediateDirectories:YES attributes:nil error:nil];
        }

        NSString *requestID = [NSUUID UUID].UUIDString;
        // 核心同步：向 LiveContainer 宿主写入切换目标，跳过过渡画面以获得丝滑切换体验
        [self syncLaunchSelectionToHost:resolvedFolder dataUUID:finalUUID requestID:requestID isJIT:app.isJITEnabled];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(YES);
            [self dispatchSwitchToApp:resolvedFolder dataUUID:finalUUID];
        });
    });
}

// MARK: - 平滑退出沙盒返回宿主主页

+ (void)presentTransitionAndReturnHomeWithCompletion:(nullable void (^)(BOOL finished))completion {
    [self setupIfNeeded];

    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];

    if (gIsMultitaskHostMode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            id gnoix = LCGnoixBridge();
            if (gnoix) {
                SEL minAllSel = NSSelectorFromString(@"minimizeAllSessions");
                if ([gnoix respondsToSelector:minAllSel]) {
                    ((void (*)(id, SEL))objc_msgSend)(gnoix, minAllSel);
                    if (completion) completion(YES);
                    return;
                }
            }
            Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
            if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
                id dockMgr = [dockMgrCls valueForKey:@"shared"];
                SEL minSel = NSSelectorFromString(@"minimizeAllWindowsWithExcept:");
                if ([dockMgr respondsToSelector:minSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(dockMgr, minSel, nil);
                }
            }
            if (completion) completion(YES);
        });
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self clearLaunchSelectionFromHost];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(YES);
            [self dispatchReturnHome];
        });
    });
}

// MARK: - 跨沙盒同步启动凭据至 LiveContainer 宿主

+ (void)syncLaunchSelectionToHost:(NSString *)folderName
                         dataUUID:(NSString *)dataUUID
                        requestID:(NSString *)requestID
                            isJIT:(BOOL)isJIT {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    // 1. 写入 LiveContainer 官方 lcUserDefaults / lcSharedDefaults (这是 LiveContainer 识别启动目标的根本途径)
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcUserDefaults")]) {
        NSUserDefaults *lcUD = [NSUserDefaults performSelector:NSSelectorFromString(@"lcUserDefaults")];
        [lcUD setObject:folderName forKey:@"selected"];
        [lcUD setObject:dataUUID forKey:@"selectedContainer"];
        [lcUD setObject:dataUUID forKey:@"lastLaunchDataUUID"];
        [lcUD setObject:requestID forKey:@"GnoixContainerLaunchRequestID"];
        [lcUD setDouble:now forKey:@"GnoixContainerLaunchRequestTime"];
        [lcUD setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
        [lcUD setBool:!isJIT forKey:@"LCIgnoreJITOnLaunch"];
        [lcUD synchronize];
    }
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcSharedDefaults")]) {
        NSUserDefaults *sharedUD = [NSUserDefaults performSelector:NSSelectorFromString(@"lcSharedDefaults")];
        [sharedUD setObject:folderName forKey:@"selected"];
        [sharedUD setObject:dataUUID forKey:@"selectedContainer"];
        [sharedUD setObject:dataUUID forKey:@"lastLaunchDataUUID"];
        [sharedUD setObject:requestID forKey:@"GnoixContainerLaunchRequestID"];
        [sharedUD setDouble:now forKey:@"GnoixContainerLaunchRequestTime"];
        [sharedUD setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
        [sharedUD setBool:!isJIT forKey:@"LCIgnoreJITOnLaunch"];
        [sharedUD synchronize];
    }

    // 2. 写入 AppGroup 共享 Suites
    NSMutableArray<NSString *> *suites = [NSMutableArray arrayWithArray:@[
        @"group.com.kdt.livecontainer.shared",
        @"group.cn.oily.gnoix.lcdata"
    ]];
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    if (sharedUtils && [sharedUtils respondsToSelector:NSSelectorFromString(@"appGroupID")]) {
        NSString *gid = [sharedUtils performSelector:NSSelectorFromString(@"appGroupID")];
        if (gid.length && ![suites containsObject:gid]) {
            [suites addObject:gid];
        }
    }
    for (NSString *suiteName in suites) {
        NSUserDefaults *grpUD = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
        [grpUD setObject:folderName forKey:@"selected"];
        [grpUD setObject:dataUUID forKey:@"selectedContainer"];
        [grpUD setObject:dataUUID forKey:@"lastLaunchDataUUID"];
        [grpUD setObject:requestID forKey:@"GnoixContainerLaunchRequestID"];
        [grpUD setDouble:now forKey:@"GnoixContainerLaunchRequestTime"];
        [grpUD setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
        [grpUD setBool:!isJIT forKey:@"LCIgnoreJITOnLaunch"];
        [grpUD synchronize];
    }

    // 3. 写入当前进程 standardUserDefaults (针对未开启数据隔离的应用)
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:folderName forKey:@"selected"];
    [ud setObject:dataUUID forKey:@"selectedContainer"];
    [ud setObject:dataUUID forKey:@"lastLaunchDataUUID"];
    [ud setObject:requestID forKey:@"GnoixContainerLaunchRequestID"];
    [ud setDouble:now forKey:@"GnoixContainerLaunchRequestTime"];
        [ud setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
    [ud setBool:!isJIT forKey:@"LCIgnoreJITOnLaunch"];
    [ud setBool:YES forKey:@"GnoixSkipGuestLaunchOverlay"];
    [ud synchronize];

    // 4. 写入物理凭据文件 next_launch_container.plist (支持 Gnoix 及原生冷启动机制)
    NSString *docs = [self realHostDocumentsDirectory];
    if (docs.length) {
        NSString *nextLaunchPath = [docs stringByAppendingPathComponent:@"next_launch_container.plist"];
        NSDictionary *payload = @{
            @"selected": folderName,
            @"selectedContainer": dataUUID ?: @"",
            @"lastLaunchDataUUID": dataUUID ?: @"",
            @"GnoixContainerLaunchRequestID": requestID,
            @"GnoixContainerLaunchRequestTime": @(now),
            @"GnoixNeedInternalJIT": @(isJIT),
            @"LCIgnoreJITOnLaunch": @(!isJIT),
            @"GnoixSkipGuestLaunchOverlay": @YES
        };
        [payload writeToFile:nextLaunchPath atomically:YES];

        // 关键安全清理：提前移除 container_launch_in_progress.flag，防止新进程被 CrashGuard 判定为异常强杀
        NSString *flagPath = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
        [[NSFileManager defaultManager] removeItemAtPath:flagPath error:nil];
    }
}

// MARK: - 清理启动凭据以安全返回宿主

+ (void)clearLaunchSelectionFromHost {
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcUserDefaults")]) {
        NSUserDefaults *lcUD = [NSUserDefaults performSelector:NSSelectorFromString(@"lcUserDefaults")];
        [lcUD removeObjectForKey:@"selected"];
        [lcUD removeObjectForKey:@"selectedContainer"];
        [lcUD removeObjectForKey:@"lastLaunchDataUUID"];
        [lcUD removeObjectForKey:@"GnoixContainerLaunchRequestID"];
        [lcUD removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
        [lcUD synchronize];
    }
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcSharedDefaults")]) {
        NSUserDefaults *sharedUD = [NSUserDefaults performSelector:NSSelectorFromString(@"lcSharedDefaults")];
        [sharedUD removeObjectForKey:@"selected"];
        [sharedUD removeObjectForKey:@"selectedContainer"];
        [sharedUD removeObjectForKey:@"lastLaunchDataUUID"];
        [sharedUD removeObjectForKey:@"GnoixContainerLaunchRequestID"];
        [sharedUD removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
        [sharedUD synchronize];
    }
    NSMutableArray<NSString *> *suites = [NSMutableArray arrayWithArray:@[
        @"group.com.kdt.livecontainer.shared",
        @"group.cn.oily.gnoix.lcdata"
    ]];
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    if (sharedUtils && [sharedUtils respondsToSelector:NSSelectorFromString(@"appGroupID")]) {
        NSString *gid = [sharedUtils performSelector:NSSelectorFromString(@"appGroupID")];
        if (gid.length && ![suites containsObject:gid]) {
            [suites addObject:gid];
        }
    }
    for (NSString *suiteName in suites) {
        NSUserDefaults *grpUD = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
        [grpUD removeObjectForKey:@"selected"];
        [grpUD removeObjectForKey:@"selectedContainer"];
        [grpUD removeObjectForKey:@"lastLaunchDataUUID"];
        [grpUD removeObjectForKey:@"GnoixContainerLaunchRequestID"];
        [grpUD removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
        [grpUD synchronize];
    }
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud removeObjectForKey:@"selected"];
    [ud removeObjectForKey:@"selectedContainer"];
    [ud removeObjectForKey:@"lastLaunchDataUUID"];
    [ud removeObjectForKey:@"GnoixContainerLaunchRequestID"];
    [ud removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
    [ud synchronize];

    NSString *docs = [self realHostDocumentsDirectory];
    if (docs.length) {
        NSString *nextLaunchPath = [docs stringByAppendingPathComponent:@"next_launch_container.plist"];
        [[NSFileManager defaultManager] removeItemAtPath:nextLaunchPath error:nil];
        NSString *flagPath = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
        [[NSFileManager defaultManager] removeItemAtPath:flagPath error:nil];
    }
}

// MARK: - 调度交接重启至新应用

+ (void)dispatchSwitchToApp:(NSString *)folderName dataUUID:(NSString *)dataUUID {
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");

    // 1. 获取宿主支持的有效 URL Scheme
    NSMutableArray<NSString *> *schemes = [NSMutableArray array];
    if (sharedUtils && [sharedUtils respondsToSelector:NSSelectorFromString(@"lcUrlSchemes")]) {
        NSArray *lcSchemes = [sharedUtils performSelector:NSSelectorFromString(@"lcUrlSchemes")];
        if ([lcSchemes isKindOfClass:[NSArray class]]) {
            for (id s in lcSchemes) {
                if ([s isKindOfClass:[NSString class]] && [s length] > 0) {
                    [schemes addObject:s];
                }
            }
        }
    }
    if (![schemes containsObject:@"livecontainer"]) [schemes addObject:@"livecontainer"];
    if (![schemes containsObject:@"gnoix"]) [schemes addObject:@"gnoix"];

    NSString *primaryScheme = schemes.firstObject ?: @"livecontainer";
    NSString *encodedFolder = LCPercentEncodeQueryValue(folderName);
    NSString *encodedUUID = LCPercentEncodeQueryValue(dataUUID);

    // 核心协议：livecontainer-launch 带参唤醒，兼容官方 LiveContainer 与 Gnoix 容器
    NSString *primaryUrlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@&folder-name=%@",
                               primaryScheme, encodedFolder, encodedUUID, encodedFolder];
    NSURL *primaryLaunchURL = [NSURL URLWithString:primaryUrlStr];

    NSLog(@"[LCSwitcher] 🚀 正在执行应用切入调度: target=%@, URL=%@", folderName, primaryUrlStr);

    void (^terminateCurrentGuest)(void) = ^{
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            NSString *docs = [self realHostDocumentsDirectory];
            if (docs.length) {
                NSString *flag = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
                [[NSFileManager defaultManager] removeItemAtPath:flag error:nil];
            }
#if defined(__arm64__)
            __asm__ __volatile__ (
                "mov x0, #31\n"
                "mov x16, #26\n"
                "svc #0x80"
            );
#endif
            kill(getpid(), SIGKILL);
        });
    };

    // 核心通道 1：调用 LiveContainer 原生 launchToGuestAppWithURL: (由官方库完成参数解析、写入配置与冷启动接管)
    SEL launchWithURLSel = NSSelectorFromString(@"launchToGuestAppWithURL:");
    if (sharedUtils && [sharedUtils respondsToSelector:launchWithURLSel]) {
        BOOL ok = ((BOOL (*)(id, SEL, id))[sharedUtils methodForSelector:launchWithURLSel])(sharedUtils, launchWithURLSel, primaryLaunchURL);
        if (ok) {
            NSLog(@"[LCSwitcher] ✅ LCSharedUtils launchToGuestAppWithURL 调度成功");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                terminateCurrentGuest();
            });
            return;
        }
    }

    // 核心通道 2：UIApplication openURL 触发 livecontainer-launch Scheme 唤醒
    UIApplication *app = [UIApplication sharedApplication];
    for (NSString *sch in schemes) {
        NSString *uStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@&folder-name=%@",
                          sch, encodedFolder, encodedUUID, encodedFolder];
        NSURL *u = [NSURL URLWithString:uStr];
        if (u && [app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
            [app openURL:u options:@{} completionHandler:nil];
        }
    }

    // 核心通道 3：LSApplicationWorkspace 原生拉起
    NSString *bundleId = [self hostBundleIdentifier];
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = (wsClass && [wsClass respondsToSelector:@selector(defaultWorkspace)]) ? [wsClass performSelector:@selector(defaultWorkspace)] : nil;
    if (workspace) {
        Class configClass = NSClassFromString(@"_LSOpenConfiguration") ?: objc_lookUpClass("_LSOpenConfiguration");
        id config = configClass ? [[configClass alloc] init] : nil;
        if (config && primaryLaunchURL && [config respondsToSelector:@selector(setFrontBoardOptions:)]) {
            NSDictionary *opts = @{@"__URL__": primaryLaunchURL.absoluteString};
            [config performSelector:@selector(setFrontBoardOptions:) withObject:opts];
        }
        SEL openSel = @selector(openApplicationWithBundleIdentifier:configuration:completionHandler:);
        if (![workspace respondsToSelector:openSel]) {
            openSel = NSSelectorFromString(@"openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:");
        }
        if ([workspace respondsToSelector:openSel]) {
            typedef void (*OpenAppFunc)(id, SEL, NSString *, id, void (^)(BOOL, NSError *));
            OpenAppFunc openFunc = (OpenAppFunc)[workspace methodForSelector:openSel];
            openFunc(workspace, openSel, bundleId, config, ^(BOOL ok, NSError *err) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    terminateCurrentGuest();
                });
            });
        }
    }

    // 核心通道 4：兜底调用 launchToGuestAppWithClassicMode:
    SEL classicSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (sharedUtils && [sharedUtils respondsToSelector:classicSel]) {
        ((BOOL (*)(id, SEL, NSUInteger))[sharedUtils methodForSelector:classicSel])(sharedUtils, classicSel, 0);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        terminateCurrentGuest();
    });
}

// MARK: - 调度安全返回宿主主页

+ (void)dispatchReturnHome {
    [self clearLaunchSelectionFromHost];

    void (^terminateCurrentGuest)(void) = ^{
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            NSString *docs = [self realHostDocumentsDirectory];
            if (docs.length) {
                NSString *flag = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
                [[NSFileManager defaultManager] removeItemAtPath:flag error:nil];
            }
#if defined(__arm64__)
            __asm__ __volatile__ (
                "mov x0, #31\n"
                "mov x16, #26\n"
                "svc #0x80"
            );
#endif
            kill(getpid(), SIGKILL);
        });
    };

    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    SEL classicSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (sharedUtils && [sharedUtils respondsToSelector:classicSel]) {
        BOOL ok = ((BOOL (*)(id, SEL, NSUInteger))[sharedUtils methodForSelector:classicSel])(sharedUtils, classicSel, 0);
        if (ok) {
            NSLog(@"[LCSwitcher] ✅ 返回宿主：LCSharedUtils launchToGuestAppWithClassicMode 调度成功");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                terminateCurrentGuest();
            });
            return;
        }
    }

    // 兜底：openURL livecontainer-relaunch
    NSArray<NSString *> *schemes = @[@"livecontainer://livecontainer-relaunch", @"gnoix://livecontainer-relaunch"];
    UIApplication *app = [UIApplication sharedApplication];
    for (NSString *str in schemes) {
        NSURL *url = [NSURL URLWithString:str];
        if (url && [app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
            [app openURL:url options:@{} completionHandler:nil];
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        terminateCurrentGuest();
    });
}

+ (void)fallbackSwitchToFolder:(NSString *)folderName dataUUID:(NSString *)dataUUID isJIT:(BOOL)isJIT completion:(nullable void (^)(BOOL finished))completion {
    NSString *requestID = [NSUUID UUID].UUIDString;
    [self syncLaunchSelectionToHost:folderName dataUUID:dataUUID requestID:requestID isJIT:isJIT];
    if (completion) completion(YES);
    [self dispatchSwitchToApp:folderName dataUUID:dataUUID];
}

+ (void)fallbackReturnHomeWithCompletion:(nullable void (^)(BOOL finished))completion {
    [self clearLaunchSelectionFromHost];
    if (completion) completion(YES);
    [self dispatchReturnHome];
}

// MARK: - 真实环境路径推导与沙盒探测

+ (NSString *)realHostDocumentsDirectory {
    // 1. 优先读取 Gnoix 注入的环境变量
    const char *envRealDocs = getenv("GNOIX_REAL_DOCUMENTS");
    if (envRealDocs && strlen(envRealDocs) > 0) {
        NSString *path = [NSString stringWithUTF8String:envRealDocs];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return path;
        }
    }

    // 2. 从 LC_HOME_PATH 推导
    const char *lcHome = getenv("LC_HOME_PATH");
    if (lcHome && strlen(lcHome) > 0) {
        NSString *path = [[NSString stringWithUTF8String:lcHome] stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return path;
        }
    }

    // 3. 从 HOME 环境变量向上推导（客态私有 Documents/Data/Application/<UUID>）
    const char *home = getenv("HOME");
    if (home && strlen(home) > 0) {
        NSString *homeStr = [NSString stringWithUTF8String:home];
        NSRange r = [homeStr rangeOfString:@"/Documents/Data/Application/"];
        if (r.location != NSNotFound) {
            NSString *docs = [homeStr substringToIndex:r.location + @"/Documents".length];
            struct stat st;
            if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                return docs;
            }
        }
        NSRange rData = [homeStr rangeOfString:@"/Data/Application/"];
        if (rData.location != NSNotFound) {
            NSString *hostHome = [homeStr substringToIndex:rData.location];
            NSString *docs = [hostHome stringByAppendingPathComponent:@"Documents"];
            struct stat st;
            if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                return docs;
            }
        }
        NSString *docs = [homeStr stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return docs;
        }
    }

    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
}

+ (NSString *)currentGuestFolderName {
    // 1. 环境变量
    const char *envAppId = getenv("LC_APP_ID");
    if (envAppId && strlen(envAppId) > 0) {
        return [NSString stringWithUTF8String:envAppId];
    }

    // 2. LiveContainer 注入的客态标识 lcGuestAppId
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcGuestAppId")]) {
        NSString *gid = [NSUserDefaults performSelector:NSSelectorFromString(@"lcGuestAppId")];
        if (gid.length > 0) {
            return gid;
        }
    }

    // 3. lcUserDefaults selected
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcUserDefaults")]) {
        NSUserDefaults *lcUD = [NSUserDefaults performSelector:NSSelectorFromString(@"lcUserDefaults")];
        NSString *sel = [lcUD stringForKey:@"selected"];
        if (sel.length > 0) {
            return sel;
        }
    }

    // 4. guestAppInfo
    if ([NSUserDefaults respondsToSelector:@selector(guestAppInfo)]) {
        NSDictionary *info = [NSUserDefaults guestAppInfo];
        NSString *bundlePath = info[@"bundlePath"];
        if (bundlePath.length > 0) {
            return [bundlePath lastPathComponent];
        }
    }

    // 5. standardUserDefaults selected
    NSString *selected = [[NSUserDefaults standardUserDefaults] stringForKey:@"selected"];
    if (selected.length > 0) {
        return selected;
    }

    // 6. fallback mainBundle
    NSString *path = [NSBundle mainBundle].bundlePath;
    if ([path hasSuffix:@".app"]) {
        return [path lastPathComponent];
    }

    return @"";
}

+ (NSString *)hostBundleIdentifier {
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"GnoixHostRealBundleIdentifier"];
    if (saved.length > 0) return saved;

    if ([NSUserDefaults respondsToSelector:@selector(lcMainBundle)]) {
        NSBundle *b = [NSUserDefaults lcMainBundle];
        if (b.bundleIdentifier.length > 0) return b.bundleIdentifier;
    }

    const char *envHostBid = getenv("LC_HOST_BUNDLE_ID");
    if (envHostBid && strlen(envHostBid) > 0) {
        return [NSString stringWithUTF8String:envHostBid];
    }

    return @"com.kdt.livecontainer";
}

+ (BOOL)isContainerGuestRunning {
    // 门禁 1：插件扩展 (.appex) 子进程不加载侧边栏
    if (LCIsMultitaskExtensionProcess()) return NO;

    // 门禁 2：LiveContainer / Gnoix 宿主自身进程（未加载单任务客体 App 时）绝不当作单任务客体
    if (LCIsLiveContainerHostProcess()) return NO;

    // 环境变量特征
    if (getenv("LC_APP_ID") || getenv("GNOIX_REAL_DOCUMENTS") || getenv("LC_HOME_PATH")) {
        return YES;
    }

    // Bundle 路径特征
    if ([[NSBundle mainBundle].bundlePath containsString:@"/Documents/Applications/"]) {
        return YES;
    }

    // LCMachOHelper 特征
    Class helperCls = NSClassFromString(@"LCMachOHelper");
    if (helperCls && [helperCls respondsToSelector:NSSelectorFromString(@"isContainerGuestRunning")]) {
        BOOL (*func)(id, SEL) = (BOOL (*)(id, SEL))[helperCls methodForSelector:NSSelectorFromString(@"isContainerGuestRunning")];
        return func(helperCls, NSSelectorFromString(@"isContainerGuestRunning"));
    }

    return NO;
}

@end

// MARK: - 宿主多任务侧边栏接管 (替代 LC / Gnoix 原生多任务侧边栏)

static CFMutableDictionaryRef gOrigDockDidMoveToWindowIMPs = NULL;
static CFMutableDictionaryRef gOrigDockSetHiddenIMPs = NULL;
static CFMutableDictionaryRef gOrigDockSetAlphaIMPs = NULL;

static void LCHideNativeMultitaskSidebarView(UIView *view) {
    if (!view) return;
    if (!view.hidden) view.hidden = YES;
    view.alpha = 0.0;
    view.userInteractionEnabled = NO;
}

static void LCStopHostMultitaskPiPIfNeeded(void) {
    id gnoix = LCGnoixBridge();
    if (gnoix) {
        BOOL inPiP = NO;
        @try { inPiP = [[gnoix valueForKey:@"isFocusedInPiP"] boolValue]; } @catch (__unused NSException *e) {}
        if (inPiP) {
            SEL stopSel = NSSelectorFromString(@"stopFocusedPiP");
            if (![gnoix respondsToSelector:stopSel]) stopSel = NSSelectorFromString(@"stopPiP");
            if (![gnoix respondsToSelector:stopSel]) stopSel = NSSelectorFromString(@"endFocusedPiP");
            if (![gnoix respondsToSelector:stopSel]) stopSel = NSSelectorFromString(@"toggleFocusedPiP");
            if ([gnoix respondsToSelector:stopSel]) {
                ((void (*)(id, SEL))objc_msgSend)(gnoix, stopSel);
            }
        }
        return;
    }

    Class pipCls = LCFindHostClass(@"PiPManager");
    if (pipCls && [pipCls respondsToSelector:@selector(shared)]) {
        id pipMgr = [pipCls valueForKey:@"shared"];
        BOOL active = NO;
        @try { active = [[pipMgr valueForKey:@"isPiP"] boolValue]; } @catch (__unused NSException *e) {}
        if (active) {
            SEL stopSel = NSSelectorFromString(@"stopPiP");
            if ([pipMgr respondsToSelector:stopSel]) {
                [pipMgr performSelector:stopSel];
            }
        }
    }
}

static void LCActivateMultitaskHostSwitcherIfNeeded(BOOL active) {
    if (active) {
        if (!gIsMultitaskHostMode) {
            gIsMultitaskHostMode = YES;
            [LCSwitcher setupIfNeeded];
            // 每次从主页新启动多任务时强制保持收起态（只露微珠，不自动展开侧边栏）
            LCSwitcher *mgr = [LCSwitcher sharedManager];
            if (mgr.overlayController.isDrawerOpen) {
                [mgr.overlayController setDrawerOpen:NO animated:NO];
            }
        } else {
            [[LCSwitcher sharedManager] performSetup];
        }
    } else if (gIsMultitaskHostMode && ![LCSwitcher isContainerGuestRunning]) {
        gIsMultitaskHostMode = NO;
        // 所有多任务子进程都结束后，LC 原生 PiP 可能还挂着一个没有内容的黑窗，这里一并收掉。
        LCStopHostMultitaskPiPIfNeeded();
        LCSwitcher *mgr = [LCSwitcher sharedManager];
        if (mgr.overlayController.isDrawerOpen) {
            [mgr.overlayController setDrawerOpen:NO animated:NO];
        }
        if (LCSharedBeadAlwaysVisible()) {
            // 常驻显示：没有运行中的应用时也把微珠留在 LC 主页上。
            [LCSwitcher setupIfNeeded];
            [mgr ensureWindowAttached];
        } else {
            if (mgr.hostOverlayView) {
                mgr.hostOverlayView.hidden = YES;
            }
            if (mgr.overlayWindow) {
                mgr.overlayWindow.hidden = YES;
            }
        }
    }
}

static void hook_NativeDock_didMoveToWindow(id self, SEL _cmd) {
    if (gOrigDockDidMoveToWindowIMPs) {
        Method m = class_getInstanceMethod(object_getClass(self), _cmd);
        IMP orig = m ? (IMP)CFDictionaryGetValue(gOrigDockDidMoveToWindowIMPs, m) : NULL;
        if (orig) {
            ((void (*)(id, SEL))orig)(self, _cmd);
        }
    }
    if ([self isKindOfClass:[UIView class]]) {
        UIView *view = (UIView *)self;
        if (view.window != nil && !view.hidden) {
            LCHideNativeMultitaskSidebarView(view);
            LCActivateMultitaskHostSwitcherIfNeeded(YES);
        } else if (view.window == nil) {
            LCActivateMultitaskHostSwitcherIfNeeded(NO);
        }
    }
}

static void hook_NativeDock_setHidden(id self, SEL _cmd, BOOL hidden) {
    if (gOrigDockSetHiddenIMPs) {
        Method m = class_getInstanceMethod(object_getClass(self), _cmd);
        IMP orig = m ? (IMP)CFDictionaryGetValue(gOrigDockSetHiddenIMPs, m) : NULL;
        if (orig) {
            ((void (*)(id, SEL, BOOL))orig)(self, _cmd, YES);
        }
    }
    if ([self isKindOfClass:[UIView class]]) {
        UIView *view = (UIView *)self;
        view.alpha = 0.0;
        view.userInteractionEnabled = NO;
        if (!hidden && view.window != nil) {
            LCActivateMultitaskHostSwitcherIfNeeded(YES);
        } else if (hidden) {
            LCActivateMultitaskHostSwitcherIfNeeded(NO);
        }
    }
}

static void hook_NativeDock_setAlpha(id self, SEL _cmd, CGFloat alpha) {
    if (gOrigDockSetAlphaIMPs) {
        Method m = class_getInstanceMethod(object_getClass(self), _cmd);
        IMP orig = m ? (IMP)CFDictionaryGetValue(gOrigDockSetAlphaIMPs, m) : NULL;
        if (orig) {
            ((void (*)(id, SEL, CGFloat))orig)(self, _cmd, 0.0);
        }
    }
    if ([self isKindOfClass:[UIView class]] && alpha > 0.01) {
        UIView *view = (UIView *)self;
        if (view.window != nil) {
            LCActivateMultitaskHostSwitcherIfNeeded(YES);
        }
    }
}

static BOOL LCIsNativeMultitaskDockClassName(NSString *clsName) {
    if (!clsName.length || [clsName hasPrefix:@"LCSwitcher"]) return NO;
    NSString *lower = clsName.lowercaseString;
    if ([lower containsString:@"keyboard"] || [lower containsString:@"input"] || [lower containsString:@"statusbar"]) {
        return NO;
    }
    return [lower containsString:@"gnoixmultitaskdockview"] ||
           [lower containsString:@"lcfloatingmenu"] ||
           [lower containsString:@"lcmultitaskdockview"] ||
           [lower containsString:@"multitaskdock"] ||
           [lower containsString:@"multitasksidebar"] ||
           [lower containsString:@"floatingmenu"];
}

static BOOL LCViewTreeContainsSceneHostingView(UIView *root) {
    if (!root) return NO;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *v = queue.firstObject;
        [queue removeObjectAtIndex:0];
        NSString *clsName = NSStringFromClass([v class]);
        if ([clsName containsString:@"SceneHosting"] || [clsName containsString:@"_UISceneLayerHostContainerView"]) {
            return YES;
        }
        [queue addObjectsFromArray:v.subviews];
    }
    return NO;
}

static void LCScanHostMultitaskStateAndHideOverlayWindows(NSSet<Class> *dockClasses) {
    if (LCIsMultitaskExtensionProcess() || [LCSwitcher isContainerGuestRunning]) return;

    BOOL hasMultitaskScene = NO;
    Class singleTaskOverlayWinCls = NSClassFromString(@"LCSwitcherOverlayWindow");

    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            if (singleTaskOverlayWinCls && [win isKindOfClass:singleTaskOverlayWinCls]) continue;
            if (win.hidden) continue;

            if (LCViewTreeContainsSceneHostingView(win)) {
                hasMultitaskScene = YES;
            }

            if (dockClasses.count > 0) {
                NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:win];
                while (queue.count > 0) {
                    UIView *v = queue.firstObject;
                    [queue removeObjectAtIndex:0];
                    if ([dockClasses containsObject:[v class]]) {
                        if (!v.hidden && v.alpha > 0.01) {
                            hasMultitaskScene = YES;
                        }
                        LCHideNativeMultitaskSidebarView(v);
                    }
                    [queue addObjectsFromArray:v.subviews];
                }
            }
        }
    }

    if (hasMultitaskScene) {
        // 隐藏原版 LC 可能使用的独立悬浮侧边栏窗口（windowLevel > Normal 且非系统窗口）
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                if (singleTaskOverlayWinCls && [win isKindOfClass:singleTaskOverlayWinCls]) continue;
                NSString *clsName = NSStringFromClass([win class]);
                if ([clsName containsString:@"Keyboard"] || [clsName containsString:@"TextEffects"] || [clsName containsString:@"StatusBar"]) continue;
                if (win.windowLevel > UIWindowLevelNormal && !LCViewTreeContainsSceneHostingView(win)) {
                    win.hidden = YES;
                    win.alpha = 0.0;
                    win.userInteractionEnabled = NO;
                }
            }
        }
        LCActivateMultitaskHostSwitcherIfNeeded(YES);
    } else if (gIsMultitaskHostMode) {
        LCActivateMultitaskHostSwitcherIfNeeded(NO);
    }
}

static void LCScanExistingWindowsForNativeDock(NSSet<Class> *dockClasses) {
    LCScanHostMultitaskStateAndHideOverlayWindows(dockClasses);
}

static void (*orig_DockMgr_showDock)(id, SEL) = NULL;
static void (*orig_DockMgr_showDockFromHidden)(id, SEL) = NULL;
static void (*orig_DockMgr_hideDock)(id, SEL) = NULL;
static void (*orig_DockMgr_addRunningApp)(id, SEL, id, id, id) = NULL;
static void (*orig_DockMgr_removeRunningApp)(id, SEL, id) = NULL;
static void (*orig_DecoratedVC_viewDidAppear)(id, SEL, BOOL) = NULL;

static void LCHideLCMultitaskDockWindow(id dockMgr) {
    UIView *windowHostingView = nil;
    if (dockMgr) {
        @try {
            windowHostingView = [dockMgr valueForKey:@"windowHostingView"];
        } @catch (__unused NSException *e) {}
    }

    // 原版 LiveContainer 3.8.x 把 MultitaskDockSwiftView (UIHostingController.view) 直接 addSubview 到 keyWindow 上
    // 注意 hostingController 在 Swift 中不是 @objc 属性，不能用 KVC，直接遍历宿主 keyWindow.subviews 精准隐藏！
    Class overlayWinCls = NSClassFromString(@"LCSwitcherOverlayWindow");
    Class virtualHostCls = NSClassFromString(@"VirtualWindowsHostView");
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            if (overlayWinCls && [win isKindOfClass:overlayWinCls]) continue;
            if (win.hidden) continue;
            UIView *rootView = win.rootViewController.view;
            for (UIView *sub in win.subviews) {
                if (sub == rootView) continue;
                if ([sub isKindOfClass:[LCSwitcherPassthroughView class]]) continue;
                if (windowHostingView && sub == windowHostingView) continue;
                if (virtualHostCls && [sub isKindOfClass:virtualHostCls]) continue;
                NSString *subClsName = NSStringFromClass([sub class]);
                BOOL isSwiftUIHostingDock = [subClsName containsString:@"UIHostingView"];
                BOOL isChildHostingControllerView = ([sub.nextResponder isKindOfClass:[UIViewController class]] &&
                                                     sub.nextResponder != win.rootViewController &&
                                                     [NSStringFromClass([sub.nextResponder class]) containsString:@"UIHostingController"]);
                if (isSwiftUIHostingDock || isChildHostingControllerView) {
                    // 仅隐藏侧边栏尺寸的浮层（避免误伤全屏内容）
                    CGFloat screenW = MAX(win.bounds.size.width, 1.0);
                    if (sub.bounds.size.width <= screenW * 0.55) {
                        sub.hidden = YES;
                        sub.alpha = 0.0;
                        sub.userInteractionEnabled = NO;
                    }
                }
            }
        }
    }
}

static BOOL LCIsHostCurrentlyMultitasking(id *outDockMgr) {
    id gnoix = LCGnoixBridge();
    if (gnoix) {
        if (outDockMgr) *outDockMgr = nil;
        @try {
            return [[gnoix valueForKey:@"isActive"] boolValue];
        } @catch (__unused NSException *e) {}
    }

    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    Class multitaskMgrCls = LCFindHostClass(@"MultitaskManager");

    id dockMgr = nil;
    if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
        dockMgr = [dockMgrCls valueForKey:@"shared"];
    }
    if (outDockMgr) *outDockMgr = dockMgr;

    // 1. MultitaskManager.isMultitasking() 以 usingMultitaskContainers 计数为准，
    // 比 windowHostingView 里可能残留的已关闭子视图更可靠；有它就以它为准。
    SEL isMultiSel = NSSelectorFromString(@"isMultitasking");
    if (multitaskMgrCls && [multitaskMgrCls respondsToSelector:isMultiSel]) {
        BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        return fn(multitaskMgrCls, isMultiSel);
    }

    // 2. 旧版 LC 没有该 class method 时，退回检查 windowHostingView
    if (dockMgr) {
        @try {
            UIView *hostView = [dockMgr valueForKey:@"windowHostingView"];
            if ([hostView isKindOfClass:[UIView class]] && hostView.subviews.count > 0) {
                return YES;
            }
        } @catch (__unused NSException *e) {}
    }

    return NO;
}

static void (*orig_Window_didAddSubview)(id, SEL, UIView *) = NULL;

static void hook_Window_didAddSubview(UIWindow *self, SEL _cmd, UIView *subview) {
    if (orig_Window_didAddSubview) {
        orig_Window_didAddSubview(self, _cmd, subview);
    } else {
        struct objc_super sup = { self, [UIView class] };
        ((void (*)(struct objc_super *, SEL, UIView *))objc_msgSendSuper)(&sup, _cmd, subview);
    }
    if (!LCIsLiveContainerHostProcess() || !subview) return;
    if ([subview isKindOfClass:[LCSwitcherPassthroughView class]]) return;
    if (subview == self.rootViewController.view) return;
    Class virtualHostCls = NSClassFromString(@"VirtualWindowsHostView");
    if (virtualHostCls && [subview isKindOfClass:virtualHostCls]) return;

    NSString *subClsName = NSStringFromClass([subview class]);
    if ([subClsName containsString:@"UIHostingView"]) {
        CGFloat screenW = MAX(self.bounds.size.width, 1.0);
        if (subview.bounds.size.width <= screenW * 0.55) {
            // 第一时间同步隐藏，避免原生多任务 Dock 闪现
            subview.hidden = YES;
            subview.alpha = 0.0;
            subview.userInteractionEnabled = NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                subview.hidden = YES;
                subview.alpha = 0.0;
                subview.userInteractionEnabled = NO;
            });
        }
    }
}

// 屏蔽列表在 LC 原生列表启动时也要生效。
// 1) hook LCAppInfo.multitaskSpecified getter：模型初始化时读取，返回 No（重启 LC 后最干净）。
// 2) 模型已缓存 .default/多开时，hook LCUtils.launchMultitaskGuestApp: 兜底拦截：
//    没有多任务窗口时直接改走单任务；有窗口时让用户确认后关闭多任务再单开，
//    绝不静默把应用又开成原生多任务。
static IMP gLCOriginalMultitaskSpecifiedIMP = NULL;
static IMP gLCOriginalLaunchMultitaskGuestIMP = NULL;
static BOOL gLCBlocklistAppInfoHookInstalled = NO;
static BOOL gLCBlocklistLaunchHookInstalled = NO;

static NSInteger LCHookedMultitaskSpecified(id self, SEL _cmd) {
    NSString *folder = nil;
    @try {
        folder = [self valueForKey:@"relativeBundlePath"];
        if (![folder isKindOfClass:[NSString class]] || !folder.length) {
            folder = [self valueForKey:@"bundlePath"];
        }
    } @catch (__unused NSException *e) {}
    if ([folder isKindOfClass:[NSString class]] && folder.length) {
        if (LCIsFolderMultitaskBlocked(folder.lastPathComponent)) {
            return 1; // MultitaskSpecifiedNo
        }
    }
    if (gLCOriginalMultitaskSpecifiedIMP) {
        return ((NSInteger (*)(id, SEL))gLCOriginalMultitaskSpecifiedIMP)(self, _cmd);
    }
    return 0;
}

static void LCLaunchBlockedAppSingleTask(NSString *selectedPath, NSString *container,
                                        void (^completion)(NSNumber *, NSError *)) {
    if (![selectedPath isKindOfClass:[NSString class]]) selectedPath = @"";
    if (![container isKindOfClass:[NSString class]]) container = @"";
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:selectedPath forKey:@"selected"];
    [defaults setObject:container forKey:@"selectedContainer"];
    [defaults synchronize];

    Class shared = LCFindHostClass(@"LCSharedUtils") ?: NSClassFromString(@"LCSharedUtils");
    BOOL launched = NO;
    if (shared) {
        SEL classicSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
        if ([shared respondsToSelector:classicSel]) {
            launched = ((BOOL (*)(id, SEL, NSUInteger))objc_msgSend)(shared, classicSel, 0);
        }
        if (!launched) {
            SEL noArgSel = NSSelectorFromString(@"launchToGuestApp");
            if ([shared respondsToSelector:noArgSel]) {
                ((void (*)(id, SEL))objc_msgSend)(shared, noArgSel);
                launched = YES;
            }
        }
        if (!launched) {
            SEL urlSel = NSSelectorFromString(@"launchToGuestAppWithURL:");
            if ([shared respondsToSelector:urlSel]) {
                NSString *encoded = LCPercentEncodeQueryValue(selectedPath);
                NSString *encodedContainer = LCPercentEncodeQueryValue(container);
                NSString *urlString = encodedContainer.length
                    ? [NSString stringWithFormat:@"livecontainer://livecontainer-launch?bundle-name=%@&container-folder-name=%@", encoded, encodedContainer]
                    : [NSString stringWithFormat:@"livecontainer://livecontainer-launch?bundle-name=%@", encoded];
                NSURL *url = [NSURL URLWithString:urlString];
                if (url) {
                    launched = ((BOOL (*)(id, SEL, NSURL *))objc_msgSend)(shared, urlSel, url);
                }
            }
        }
    }

    if (!launched) {
        NSString *encoded = LCPercentEncodeQueryValue(selectedPath);
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"livecontainer://livecontainer-launch?bundle-name=%@", encoded]];
        if (url) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
            launched = YES;
        }
    }

    if (!launched) {
        LCClearLaunchSelectionDefaults();
    }
    // 不再向 LC 回传 NSError：LC 的错误弹窗在我们的启动拦截里会卡住按钮。
    // 启动成功与否都以 nil 完成，至少不会弹一个点不动的“已取消启动”。
    if (completion) {
        completion(nil, nil);
    }
}

static void LCHookedLaunchMultitaskGuestApp(id self, SEL _cmd, NSString *displayName, id completion) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *selectedPath = [defaults stringForKey:@"selected"];
    NSString *container = [defaults stringForKey:@"selectedContainer"];
    if (![selectedPath isKindOfClass:[NSString class]]) selectedPath = @"";
    if (![container isKindOfClass:[NSString class]]) container = @"";
    NSString *folder = selectedPath.lastPathComponent;
    if (!folder.length || !LCIsFolderMultitaskBlocked(folder)) {
        if (gLCOriginalLaunchMultitaskGuestIMP) {
            ((void (*)(id, SEL, NSString *, id))gLCOriginalLaunchMultitaskGuestIMP)(self, _cmd, displayName, completion);
        }
        return;
    }

    void (^callback)(NSNumber *, NSError *) = completion;
    // 先把 LC 的启动目标清掉：取消/失败/重启都不会自动拉起这个应用。
    LCClearLaunchSelectionDefaults();

    Class mmCls = LCFindHostClass(@"MultitaskManager");
    SEL isMtSel = NSSelectorFromString(@"isMultitasking");
    BOOL multitasking = mmCls && [mmCls respondsToSelector:isMtSel] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(mmCls, isMtSel);

    if (!multitasking) {
        LCLaunchBlockedAppSingleTask(selectedPath, container, callback);
        return;
    }

    // 恢复「是否关闭多任务」确认框，但取消时不再回传 NSError，
    // 避免 LC 弹出点不动的「已取消启动」错误框。
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已屏蔽多任务"
                                                                       message:@"该应用已加入多任务屏蔽。单开启动会关闭当前所有多任务窗口，是否继续？"
                                                                preferredStyle:UIAlertControllerStyleAlert];
        __block BOOL handled = NO;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *action) {
            if (handled) return;
            handled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                // 只结束这次启动请求，不把错误交给 LC，因此不会弹「已取消启动」。
                if (callback) callback(nil, nil);
            });
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"关闭多任务并单开" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
            if (handled) return;
            handled = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCSwitcher *manager = [LCSwitcher sharedManager];
                [manager.overlayController closeAllMultitaskProcesses];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    LCLaunchBlockedAppSingleTask(selectedPath, container, callback);
                });
            });
        }]];
        UIViewController *presenter = LCLaunchAlertPresenterViewController();
        if (presenter) {
            [presenter presentViewController:alert animated:YES completion:nil];
        } else if (callback) {
            callback(nil, nil);
        }
    });
}

static void LCInstallMultitaskBlocklistHooksIfNeeded(void) {
    if (!gLCBlocklistAppInfoHookInstalled) {
        Class cls = LCFindHostClass(@"LCAppInfo");
        SEL sel = NSSelectorFromString(@"multitaskSpecified");
        Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
        if (method) {
            gLCOriginalMultitaskSpecifiedIMP = method_setImplementation(method, (IMP)LCHookedMultitaskSpecified);
            gLCBlocklistAppInfoHookInstalled = YES;
        }
    }
    if (!gLCBlocklistLaunchHookInstalled) {
        Class utils = LCFindHostClass(@"LCUtils");
        SEL sel = NSSelectorFromString(@"launchMultitaskGuestApp:completionHandler:");
        Method method = utils ? class_getClassMethod(utils, sel) : NULL;
        if (method) {
            gLCOriginalLaunchMultitaskGuestIMP = method_setImplementation(method, (IMP)LCHookedLaunchMultitaskGuestApp);
            gLCBlocklistLaunchHookInstalled = YES;
        }
    }
}

static void LCInstallMultitaskSidebarReplacementHooksIfNeeded(void) {
    if (LCIsMultitaskExtensionProcess()) return;
    if ([LCSwitcher isContainerGuestRunning]) return;
    if (!LCIsLiveContainerHostProcess()) return;
    if (gMultitaskHooksInstalled) return;
    LCInstallMultitaskBlocklistHooksIfNeeded();
    gMultitaskHooksInstalled = YES;

    // 仅给 UIWindow 自身添加 didAddSubview:，第一时间拦截原版 Dock 浮层（不修改 UIView 基类）
    SEL didAddSel = @selector(didAddSubview:);
    if (!class_addMethod([UIWindow class], didAddSel, (IMP)hook_Window_didAddSubview, "v@:@")) {
        Method m = class_getInstanceMethod([UIWindow class], didAddSel);
        if (m && method_getImplementation(m) != (IMP)hook_Window_didAddSubview) {
            orig_Window_didAddSubview = (void (*)(id, SEL, UIView *))method_setImplementation(m, (IMP)hook_Window_didAddSubview);
        }
    }

    // 监听 GnoixMultitaskBridge 状态广播（0ms 事件驱动刷新，无需等待定时器）
    [[NSNotificationCenter defaultCenter] addObserverForName:@"GnoixMultitaskSessionsDidChange"
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *note) {
        if (LCIsMultitaskExtensionProcess() || [LCSwitcher isContainerGuestRunning]) return;
        BOOL hasMultitask = LCIsHostCurrentlyMultitasking(NULL);
        LCActivateMultitaskHostSwitcherIfNeeded(hasMultitask);
        if (hasMultitask) {
            LCSwitcher *mgr = [LCSwitcher sharedManager];
            if (mgr.hostOverlayView && mgr.hostOverlayView.superview) {
                [mgr.hostOverlayView.superview bringSubviewToFront:mgr.hostOverlayView];
            }
            [mgr.overlayController refreshAppList];
        }
    }];

    NSNotificationCenter *updateCenter = [NSNotificationCenter defaultCenter];
    [updateCenter addObserverForName:UIApplicationDidEnterBackgroundNotification
                              object:nil
                               queue:[NSOperationQueue mainQueue]
                          usingBlock:^(__unused NSNotification *note) {
        if (LCIsMultitaskExtensionProcess() || [LCSwitcher isContainerGuestRunning]) return;
        if (!LCIsHostCurrentlyMultitasking(NULL)) {
            LCStopHostMultitaskPiPIfNeeded();
        }
    }];
    [updateCenter addObserverForName:UIApplicationWillTerminateNotification
                              object:nil
                               queue:[NSOperationQueue mainQueue]
                          usingBlock:^(__unused NSNotification *note) {
        if (LCIsMultitaskExtensionProcess() || [LCSwitcher isContainerGuestRunning]) return;
        LCStopHostMultitaskPiPIfNeeded();
    }];

    // 延时 0.8 秒待宿主就绪后启动 0.15s 轻量级多任务状态同步
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        static NSTimer *sHostMultitaskSyncTimer = nil;
        if (sHostMultitaskSyncTimer) return;
        sHostMultitaskSyncTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer * _Nonnull timer) {
            if (LCIsMultitaskExtensionProcess() || [LCSwitcher isContainerGuestRunning]) {
                [timer invalidate];
                sHostMultitaskSyncTimer = nil;
                return;
            }
            if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
                return;
            }
            LCAttachBeadSettingsButtonToMultitaskNavBarIfNeeded();
            id dockMgr = nil;
            BOOL hasMultitask = LCIsHostCurrentlyMultitasking(&dockMgr);
            if (hasMultitask) {
                LCHideLCMultitaskDockWindow(dockMgr);
                LCActivateMultitaskHostSwitcherIfNeeded(YES);
                // 全局完全全屏（isCollapsed）时所有子进程最大化；
                // 另外尊重 LC 原生「默认最大化窗口」设置（LCLaunchMultitaskMaximized）：
                // 新拉起的子进程只自动最大化一次，用户手动还原后不再强行干预。
                LCSwitcher *hostManager = [LCSwitcher sharedManager];
                BOOL collapsed = NO;
                BOOL collapsedReadOK = NO;
                @try {
                    collapsed = [[dockMgr valueForKey:@"isCollapsed"] boolValue];
                    collapsedReadOK = YES;
                } @catch (__unused NSException *e) {}

                // 持久化全屏：记住用户最后一次选择；重启 LC 或新开子进程后，
                // 若 LC 把 isCollapsed 重置了，自动恢复一次，之后由用户手动切换。
                NSTimeInterval fullscreenNow = [NSDate date].timeIntervalSince1970;
                BOOL desiredFullscreen = LCLoadPersistedMultitaskFullscreen();
                // Gnoix 的全屏状态是 isFocusedMaximized，不是 isCollapsed；这里只同步 LC 原生 dock。
                if (!LCGnoixBridge() && collapsedReadOK && desiredFullscreen != collapsed &&
                    fullscreenNow - gLCFullscreenSyncAt > 0.6 &&
                    [hostManager.overlayController allActiveDecoratedSceneVCs].count > 0) {
                    [hostManager.overlayController toggleActiveMultitaskTrueFullscreen];
                    gLCFullscreenSyncAt = fullscreenNow;
                    @try { collapsed = [[dockMgr valueForKey:@"isCollapsed"] boolValue]; } @catch (__unused NSException *e) {}
                    [hostManager.overlayController.drawerView setTrueFullscreenActive:collapsed];
                }

                NSUserDefaults *lcDefaults = [NSUserDefaults standardUserDefaults];
                if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcUserDefaults")]) {
                    id candidate = [NSUserDefaults performSelector:NSSelectorFromString(@"lcUserDefaults")];
                    if ([candidate isKindOfClass:[NSUserDefaults class]]) {
                        lcDefaults = (NSUserDefaults *)candidate;
                    }
                }
                BOOL defaultMax = [[NSUserDefaults standardUserDefaults] boolForKey:@"LCLaunchMultitaskMaximized"] ||
                                  [lcDefaults boolForKey:@"LCLaunchMultitaskMaximized"];

                if (collapsed || defaultMax) {
                    static NSMutableSet<NSString *> *sDefaultMaximizedUUIDs = nil;
                    if (!sDefaultMaximizedUUIDs) sDefaultMaximizedUUIDs = [NSMutableSet set];
                    NSMutableSet<NSString *> *currentUUIDs = [NSMutableSet set];
                    LCSwitcher *mgr = [LCSwitcher sharedManager];
                    for (UIViewController *dvc in [mgr.overlayController allActiveDecoratedSceneVCs]) {
                        @try {
                            NSString *uuid = [dvc valueForKey:@"dataUUID"];
                            if (uuid.length) [currentUUIDs addObject:uuid];
                            BOOL isMax = [[dvc valueForKey:@"isMaximized"] boolValue];
                            BOOL shouldMaximize = collapsed ||
                                (defaultMax && uuid.length > 0 && ![sDefaultMaximizedUUIDs containsObject:uuid]);
                            if (!isMax && shouldMaximize && [dvc respondsToSelector:NSSelectorFromString(@"maximizeWindow")]) {
                                [dvc performSelector:NSSelectorFromString(@"maximizeWindow")];
                                BOOL nowMax = [[dvc valueForKey:@"isMaximized"] boolValue];
                                if (defaultMax && uuid.length > 0 && nowMax) {
                                    [sDefaultMaximizedUUIDs addObject:uuid];
                                }
                            } else if (defaultMax && isMax && uuid.length > 0) {
                                [sDefaultMaximizedUUIDs addObject:uuid];
                            }
                        } @catch (__unused NSException *e) {}
                    }
                    [sDefaultMaximizedUUIDs intersectSet:currentUUIDs];
                }
            } else if (gIsMultitaskHostMode) {
                LCActivateMultitaskHostSwitcherIfNeeded(NO);
            }
        }];
    });
}

// MARK: - 动态库构造器入口 (自动监听生命周期 + dlopen 延迟注入立即挂载)

__attribute__((constructor)) static void LCSwitcherInit(void) {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCSwitcher setupIfNeeded];
        });

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCSwitcher setupIfNeeded];
        }];

        [nc addObserverForName:UISceneWillConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCSwitcher setupIfNeeded];
        }];

        [nc addObserverForName:UISceneDidActivateNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCSwitcher setupIfNeeded];
        }];

        // 合并版：自动检查交给 LG* 网格模块的更新器统一处理（下载 → SHA-256 →
        // 替换 → 提示手动签名），这里不再重复请求 GitHub，避免两次弹窗。
        // [LCSwitcherUpdateChecker scheduleAutomaticCheckIfNeeded];
    }
}
