#import "LC32SettingsViewController.h"
#import "LC32EnvFile.h"
#import "LC32GameLibrary.h"
#import "LC32BuiltinGameSettings.h"

typedef NS_ENUM(NSInteger, LC32SettingKind) {
    LC32SettingKindSwitch,
    LC32SettingKindChoice,
};

/* A variable with its own row. Anything else in the file is listed under
 * "Other Variables". */
@interface LC32Setting : NSObject
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) NSString *title;
// The explanation: what it is, a list of name/text pairs, and a last remark.
// A choice lists its described options instead of points.
@property(nonatomic, copy) NSString *detail;
@property(nonatomic, copy, nullable) NSArray<NSArray<NSString *> *> *points;
@property(nonatomic, copy, nullable) NSString *note;
@property(nonatomic) LC32SettingKind kind;
// Switch: state when the variable is not set, and the values written.
@property(nonatomic) BOOL defaultOn;
@property(nonatomic) BOOL presenceOnly; // runtime checks only that it is set
@property(nonatomic) BOOL exactOn;      // on only when the value is onValue
@property(nonatomic, copy) NSString *onValue;
@property(nonatomic, copy, nullable) NSString *offValue;
// Choice: title, value and, where it needs one, a description; value NSNull =
// not set (runtime default, or the global/IPA value on a game's page).
@property(nonatomic, copy) NSArray<NSArray *> *options;
@end

@implementation LC32Setting
@end

static LC32Setting *LC32SwitchSetting(NSString *key, NSString *title,
        NSString *detail, BOOL defaultOn, BOOL presenceOnly,
        NSString *onValue, NSString *offValue) {
    LC32Setting *setting = [LC32Setting new];
    setting.key = key;
    setting.title = title;
    setting.detail = detail;
    setting.kind = LC32SettingKindSwitch;
    setting.defaultOn = defaultOn;
    setting.presenceOnly = presenceOnly;
    setting.onValue = onValue;
    setting.offValue = offValue;
    return setting;
}

static LC32Setting *LC32ChoiceSetting(NSString *key, NSString *title,
        NSString *detail, NSArray<NSArray *> *options) {
    LC32Setting *setting = [LC32Setting new];
    setting.key = key;
    setting.title = title;
    setting.detail = detail;
    setting.kind = LC32SettingKindChoice;
    setting.options = options;
    return setting;
}

/* A line of an explanation's list. */
static NSArray<NSString *> *LC32Point(NSString *name, NSString *text) {
    return @[name, text];
}

/* A choice's option with its description. */
static NSArray *LC32Option(NSString *title, id value, NSString *description) {
    return @[title, value, description];
}

static LC32Setting *LC32AspectSetting(void) {
    LC32Setting *setting = LC32SwitchSetting(@"LC32_ASPECT",
        @"Original Aspect Ratio",
        @"Shows each iPhone game in the shape iOS gave it on later iPhones:",
        NO, NO, @"original", nil);
    setting.exactOn = YES;
    setting.points = @[
        LC32Point(@"3:2", @"games without an iPhone 5 launch image"),
        LC32Point(@"16:9", @"games with an iPhone 5 launch image"),
        LC32Point(@"375×667", @"iOS 8+ games made for the iPhone 6 (414×736 "
            "on the largest phones)"),
    ];
    setting.note = @"When off, LiveExec32's per-game rules apply, which show "
        "some games full screen. A game can choose otherwise under Per-Game "
        "Settings.";
    return setting;
}

static LC32Setting *LC32ClassicIPadSetting(void) {
    LC32Setting *setting = LC32SwitchSetting(@"LC32_IPAD_CLASSIC_SCREEN",
        @"Classic iPad Screen for All Games",
        @"Every old iPad game (built before iOS 9) sees the 1024×768 screen it "
        "was made for, scaled up to fit this iPad. On a 12.9-inch iPad it fills "
        "the screen exactly.", NO, NO, @"1", nil);
    setting.exactOn = YES;
    setting.points = @[
        LC32Point(@"Get it by default",
            @"iPad-only games, 9mm, Ancient War 2, Doodle Fit, Eternity "
            "Warriors, Modern Combat 4, Monsters Run, RAGE HD, RoomBreak 4, "
            "Zombie Highway, Zuma's Revenge HD, and Zen Garden on smaller "
            "iPads"),
        LC32Point(@"Can break with it",
            @"games that scale to any screen size (Unity games; Air Mail is "
            "excluded automatically)"),
        LC32Point(@"For one game",
            @"Per-Game Settings > Screen Shape: 4:3 for the 1024×768 screen, "
            "Full Screen for this iPad's own"),
    ];
    return setting;
}

static LC32Setting *LC32ShapeSetting(NSArray *inherit) {
    return LC32ChoiceSetting(@"LC32_ASPECT", @"Screen Shape",
        @"The shape of the screen this game sees.", @[
        inherit,
        LC32Option(@"Automatic", @"auto", @"LiveExec32's per-game rules"),
        LC32Option(@"Original", @"original",
            @"The shape iOS gave this game: 3:2, 16:9, or 375×667 for iOS 8+ "
            "games made for the iPhone 6"),
        LC32Option(@"3:2", @"3:2",
            @"Always 320×480 (the 3.5-inch iPhone screen), even with an "
            "iPhone 5 or newer launch image"),
        LC32Option(@"16:9", @"wide",
            @"Always a 16:9 screen (320×568, or 375×667 / 414×736 for iOS 8+ "
            "games), even for 3:2 or iPhone X games. Works only in games that "
            "adapt to the screen size"),
        LC32Option(@"4:3", @"4:3",
            @"The iPad's shape. Games with an iPad layout get the 1024×768 "
            "iPad screen on an iPad. iPhone-only games get 360×480, which works "
            "only if the game adapts to the screen size (Cut the Rope: 320×480 "
            "on an iPad)"),
        LC32Option(@"Full Screen", @"fill",
            @"No black bars. Some games draw for a fixed size and break"),
    ]);
}

/* first: the option for "not set". */
static LC32Setting *LC32ScaleSetting(NSArray *first) {
    return LC32ChoiceSetting(@"LC32_CANVAS_SCALE", @"Render Scale",
        @"How many pixels per point games render at.", @[
        first,
        LC32Option(@"1×", @"1", @"Blurry but much cooler"),
        LC32Option(@"2×", @"2", @"The original Retina look"),
        LC32Option(@"3×", @"3", @"Sharper but heavier; can confuse some "
            "engines. Needs a 3× screen (iPads have 2×)"),
    ]);
}

static LC32Setting *LC32FrameRateSetting(NSArray *first) {
    return LC32ChoiceSetting(@"LC32_MAX_FPS", @"Frame Rate Cap",
        @"The biggest lever against heat.", @[
        first,
        LC32Option(@"30 fps", @"30", @"Roughly halves the work in games that "
            "otherwise run at 60"),
        LC32Option(@"60 fps", @"60", @"The screen rate old games were made for"),
        LC32Option(@"120 fps", @"120", @"Only helps games that draw as fast as "
            "they can, such as 9mm; needs a 120 Hz screen"),
        LC32Option(@"No Cap", @"0", @"Hotter, and some games run too fast on "
            "a 120 Hz screen"),
    ]);
}

static LC32Setting *LC32DeviceModelSetting(void) {
    LC32Setting *setting = LC32ChoiceSetting(@"LC32_GUEST_MACHINE",
        @"Device Model",
        @"The model this game is told it runs on (hw.machine). Some games "
        "pick their quality level from it.", @[
        LC32Option(@"Automatic", NSNull.null, @"LiveExec32's choice for games "
            "known to need one, else this device's own model"),
        LC32Option(@"Real Device", @"", @"Always this device's own model"),
        @[@"iPhone 4 (iPhone3,1)", @"iPhone3,1"],
        @[@"iPhone 4S (iPhone4,1)", @"iPhone4,1"],
        @[@"iPhone 5 (iPhone5,2)", @"iPhone5,2"],
        @[@"iPhone 5s (iPhone6,2)", @"iPhone6,2"],
        @[@"iPhone 6 (iPhone7,2)", @"iPhone7,2"],
        @[@"iPad 2 (iPad2,1)", @"iPad2,1"],
        @[@"iPad 3 (iPad3,1)", @"iPad3,1"],
        @[@"iPad 4 (iPad3,4)", @"iPad3,4"],
        @[@"iPad Air (iPad4,1)", @"iPad4,1"],
    ]);
    setting.note = @"An older model can unlock quality levels a game does not "
        "give to devices newer than itself.";
    return setting;
}

#pragma mark - Explanations

/* "• Name – text" lines between the first sentence and the last remark. */
static NSAttributedString *LC32ExplanationText(NSString *detail,
        NSArray<NSArray<NSString *> *> *points, NSString *note) {
    UIFont *font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    UIFont *bold = [UIFont fontWithDescriptor:[font.fontDescriptor
        fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold]
            ?: font.fontDescriptor size:0];
    NSMutableParagraphStyle *plain = [NSMutableParagraphStyle new];
    plain.paragraphSpacing = ceil(font.lineHeight * 0.4);
    NSMutableParagraphStyle *item = [plain mutableCopy];
    const CGFloat indent = ceil(font.pointSize * 0.9);
    item.headIndent = indent;
    item.tabStops = @[[[NSTextTab alloc]
        initWithTextAlignment:NSTextAlignmentNatural location:indent options:@{}]];

    NSMutableAttributedString *text = [NSMutableAttributedString new];
    void (^append)(NSString *, UIFont *, NSParagraphStyle *) =
            ^(NSString *string, UIFont *stringFont, NSParagraphStyle *style) {
        // Keep sizes such as 1024×768 on one line.
        string = [string stringByReplacingOccurrencesOfString:@"×"
            withString:@"\u2060×\u2060"];
        [text appendAttributedString:[[NSAttributedString alloc]
            initWithString:string attributes:@{
                NSFontAttributeName: stringFont,
                NSForegroundColorAttributeName: UIColor.labelColor,
                NSParagraphStyleAttributeName: style}]];
    };
    append(detail, font, plain);
    for(NSArray<NSString *> *point in points) {
        append(@"\n•\t", font, item);
        append(point[0], bold, item);
        append([@" – " stringByAppendingString:point[1]], font, item);
    }
    if(note) append([@"\n" stringByAppendingString:note], font, plain);
    return text;
}

/* options: the setting's, with the titles its page shows. */
static NSAttributedString *LC32SettingExplanation(LC32Setting *setting,
        NSArray<NSArray *> *options) {
    NSMutableArray<NSArray<NSString *> *> *points =
        [NSMutableArray arrayWithArray:setting.points ?: @[]];
    for(NSArray *option in options) {
        if(option.count > 2) [points addObject:@[option[0], option[2]]];
    }
    return LC32ExplanationText(setting.detail, points, setting.note);
}

#pragma mark - Setting row

/* A setting's name with an "i" button right after it, then its value (choice
 * rows) or a switch as the accessory view. The value moves below the name when
 * both do not fit on one line. */
@interface LC32SettingCell : UITableViewCell
@property(nonatomic, copy, nullable) void (^onInfo)(UIButton *button);
- (void)setTitle:(NSString *)title value:(nullable NSString *)value;
@end

@implementation LC32SettingCell {
    UILabel *_titleLabel;
    UILabel *_valueLabel;
    UIButton *_infoButton;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style
        reuseIdentifier:(NSString *)reuseIdentifier {
    if((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
        _titleLabel = [UILabel new];
        _valueLabel = [UILabel new];
        _valueLabel.textColor = UIColor.secondaryLabelColor;
        for(UILabel *label in @[_titleLabel, _valueLabel]) {
            label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
            label.adjustsFontForContentSizeCategory = YES;
            label.numberOfLines = 0;
        }
        _infoButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_infoButton setImage:[UIImage systemImageNamed:@"info.circle"
            withConfiguration:[UIImageSymbolConfiguration
                configurationWithTextStyle:UIFontTextStyleSubheadline]]
            forState:UIControlStateNormal];
        [_infoButton addTarget:self action:@selector(showInfo)
            forControlEvents:UIControlEventTouchUpInside];
        for(UIView *view in @[_titleLabel, _infoButton, _valueLabel]) {
            [self.contentView addSubview:view];
        }
    }
    return self;
}

- (void)setTitle:(NSString *)title value:(NSString *)value {
    _titleLabel.text = title;
    _valueLabel.text = value;
    _valueLabel.hidden = value == nil;
    _infoButton.accessibilityLabel = [@"About " stringByAppendingString:title];
    [self setNeedsLayout];
}

- (void)showInfo {
    if(self.onInfo) self.onInfo(_infoButton);
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.onInfo = nil;
}

static CGSize LC32FittedSize(UIView *view, CGFloat width) {
    const CGSize size = [view sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)];
    return CGSizeMake(MIN(ceil(size.width), width), ceil(size.height));
}

/* Places the views in contentView, whose width leaves out the accessory, and
 * returns the height they need. */
- (CGFloat)arrangeViews {
    static const CGFloat infoGap = 6, valueGap = 12, lineGap = 3;
    const CGSize content = self.contentView.bounds.size;
    const UIEdgeInsets margins = self.contentView.layoutMargins;
    // The same insets as the table's standard rows.
    const NSDirectionalEdgeInsets insets = UIListContentConfiguration
        .valueCellConfiguration.directionalLayoutMargins;
    const CGFloat width = MAX(0, content.width - margins.left - margins.right);
    const CGSize info = LC32FittedSize(_infoButton, CGFLOAT_MAX);
    const CGSize title = LC32FittedSize(_titleLabel,
        MAX(0, width - infoGap - info.width));
    const CGSize oneLineTitle = LC32FittedSize(_titleLabel, CGFLOAT_MAX);
    CGSize value = _valueLabel.hidden ? CGSizeZero
        : LC32FittedSize(_valueLabel, CGFLOAT_MAX);
    const BOOL below = !_valueLabel.hidden && oneLineTitle.width + infoGap +
        info.width + valueGap + value.width > width;
    if(below) value = LC32FittedSize(_valueLabel, width);

    const CGFloat firstLine = below ? title.height : MAX(title.height, value.height);
    const CGFloat used = firstLine + (below ? lineGap + value.height : 0);
    const CGFloat top = MAX(insets.top, (content.height - used) / 2);
    const CGFloat middle = top + firstLine / 2;
    CGRect titleFrame = {{0, middle - title.height / 2}, title};
    CGRect infoFrame = {{title.width + infoGap, middle - info.height / 2}, info};
    CGRect valueFrame = {{below ? 0 : width - value.width,
        below ? top + firstLine + lineGap : middle - value.height / 2}, value};
    const BOOL mirrored = self.effectiveUserInterfaceLayoutDirection ==
        UIUserInterfaceLayoutDirectionRightToLeft;
    CGRect *frames[] = {&titleFrame, &infoFrame, &valueFrame};
    for(unsigned i = 0; i < 3; i++) {
        if(mirrored) frames[i]->origin.x = width - CGRectGetMaxX(*frames[i]);
        frames[i]->origin.x += margins.left;
    }
    _titleLabel.frame = titleFrame;
    _infoButton.frame = infoFrame;
    _valueLabel.frame = valueFrame;
    return insets.top + used + insets.bottom;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self arrangeViews];
}

- (CGSize)systemLayoutSizeFittingSize:(CGSize)targetSize
        withHorizontalFittingPriority:(UILayoutPriority)horizontal
        verticalFittingPriority:(UILayoutPriority)vertical {
    // UITableViewCell sizes contentView for the accessory in its layout pass.
    CGRect bounds = self.bounds;
    bounds.size.width = targetSize.width;
    self.bounds = bounds;
    [self setNeedsLayout];
    [self layoutIfNeeded];
    const CGFloat accessory = self.accessoryView
        ? CGRectGetHeight(self.accessoryView.bounds) + 16 : 0;
    return CGSizeMake(targetSize.width,
        MAX(44, MAX([self arrangeViews], accessory)));
}

/* A finger-sized target around the small symbol. */
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if(!hit || [hit isKindOfClass:UIControl.class]) return hit;
    const CGRect symbol = [_infoButton convertRect:_infoButton.bounds toView:self];
    const CGRect target = CGRectInset(symbol,
        MIN(0, (CGRectGetWidth(symbol) - 44) / 2),
        MIN(0, (CGRectGetHeight(symbol) - 44) / 2));
    return CGRectContainsPoint(target, point) ? _infoButton : hit;
}

@end

/* What something is, in a popover next to its "i" button. The presenter sets
 * the popover's source. */
@interface LC32InfoViewController : UIViewController
        <UIPopoverPresentationControllerDelegate>
- (instancetype)initWithTitle:(NSString *)title text:(NSAttributedString *)text;
@end

@implementation LC32InfoViewController {
    NSAttributedString *_text;
}

- (instancetype)initWithTitle:(NSString *)title text:(NSAttributedString *)text {
    if((self = [super initWithNibName:nil bundle:nil])) {
        self.title = title;
        _text = [text copy];
        self.modalPresentationStyle = UIModalPresentationPopover;
        UIPopoverPresentationController *popover = self.popoverPresentationController;
        popover.delegate = self;
        popover.permittedArrowDirections =
            UIPopoverArrowDirectionUp | UIPopoverArrowDirectionDown;
    }
    return self;
}

/* Stay a popover on iPhones too. */
- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:
        (UIPresentationController *)controller
        traitCollection:(UITraitCollection *)traitCollection {
    return UIModalPresentationNone;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    UILabel *title = [UILabel new];
    title.text = self.title;
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    title.accessibilityTraits |= UIAccessibilityTraitHeader;
    UILabel *detail = [UILabel new];
    detail.attributedText = _text;
    for(UILabel *label in @[title, detail]) {
        label.numberOfLines = 0;
        label.adjustsFontForContentSizeCategory = YES;
    }

    UIStackView *stack = [[UIStackView alloc]
        initWithArrangedSubviews:@[title, detail]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6;
    stack.layoutMarginsRelativeArrangement = YES;
    stack.insetsLayoutMarginsFromSafeArea = NO;
    stack.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(16, 18, 16, 18);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [UIScrollView new]; // long text in large type
    scroll.alwaysBounceVertical = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [self.view addSubview:scroll];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide; // leaves out the arrow
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];
    const CGFloat width = 320;
    self.preferredContentSize = CGSizeMake(width, ceil([stack
        systemLayoutSizeFittingSize:CGSizeMake(width, 0)
        withHorizontalFittingPriority:UILayoutPriorityRequired
        verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height));
}

@end

#pragma mark - Choice list

@interface LC32ChoiceViewController : UITableViewController
@property(nonatomic, strong) LC32Setting *setting;
@property(nonatomic, copy) NSArray<NSArray *> *options;
@property(nonatomic, copy, nullable) NSString *currentValue;
@property(nonatomic, copy) void (^onSelect)(NSString *_Nullable value);
@end

@implementation LC32ChoiceViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.setting.title;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"choice"];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.options.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    // The options carry their own descriptions.
    return self.setting.note ? [NSString stringWithFormat:@"%@\n\n%@",
        self.setting.detail, self.setting.note] : self.setting.detail;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
        cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"choice"
        forIndexPath:indexPath];
    NSArray *option = self.options[(NSUInteger)indexPath.row];
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    content.text = option[0];
    content.secondaryText = option.count > 2 ? option[2] : nil;
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.secondaryTextProperties.numberOfLines = 0;
    cell.contentConfiguration = content;
    id value = option[1];
    BOOL selected = value == NSNull.null ? self.currentValue == nil :
        [self.currentValue isEqualToString:value];
    cell.accessoryType = selected ?
        UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    id value = self.options[(NSUInteger)indexPath.row][1];
    NSString *selected = value == NSNull.null ? nil : value;
    self.currentValue = selected;
    self.onSelect(selected);
    [tableView reloadData];
    [self.navigationController popViewControllerAnimated:YES];
}

@end

#pragma mark - Settings

typedef NS_ENUM(NSInteger, LC32SectionKind) {
    LC32SectionKindAbout,
    LC32SectionKindGames,
    LC32SectionKindSettings,
    LC32SectionKindAdvanced,
    LC32SectionKindOther,
    LC32SectionKindReset,
};

@interface LC32SettingsSection : NSObject
@property(nonatomic) LC32SectionKind kind;
@property(nonatomic, copy, nullable) NSString *title;
@property(nonatomic, copy, nullable) NSString *footer;
@property(nonatomic, copy) NSArray<LC32Setting *> *settings;
@end

@implementation LC32SettingsSection
@end

static LC32SettingsSection *LC32Section(LC32SectionKind kind, NSString *title,
        NSString *footer, NSArray<LC32Setting *> *settings) {
    LC32SettingsSection *section = [LC32SettingsSection new];
    section.kind = kind;
    section.title = title;
    section.footer = footer;
    section.settings = settings ?: @[];
    return section;
}

/* The main page's rows. */
static NSArray<LC32SettingsSection *> *LC32MainSettingSections(void) {
    NSMutableArray<LC32SettingsSection *> *sections = [NSMutableArray array];
    if(UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        [sections addObject:LC32Section(LC32SectionKindSettings, @"iPad", nil,
            @[LC32ClassicIPadSetting()])];
    }
    [sections addObject:LC32Section(LC32SectionKindSettings, @"Screen", nil, @[
        LC32AspectSetting(),
        LC32ScaleSetting(LC32Option(@"Default", NSNull.null, @"2× for most older "
            "games, the screen's own scale for iOS 8+ games")),
    ])];
    [sections addObject:LC32Section(LC32SectionKindSettings, @"Performance", nil, @[
        LC32FrameRateSetting(LC32Option(@"Default", NSNull.null, @"60 fps (9mm: 120)")),
    ])];
    return sections;
}

static LC32Setting *LC32ExactSwitchSetting(NSString *key, NSString *title,
        NSString *summary, BOOL defaultOn, BOOL onMain, NSString *onValue,
        NSString *offValue) {
    LC32Setting *setting = LC32SwitchSetting(key, title, summary, defaultOn,
        onMain, onValue, offValue);
    setting.exactOn = YES;
    return setting;
}

/* The Advanced page's rows: rarely needed, or only to rule something out. */
static NSArray<LC32SettingsSection *> *LC32AdvancedSettingSections(void) {
    return @[
        LC32Section(LC32SectionKindSettings, @"Performance", nil, @[
            LC32SwitchSetting(@"LC32_FAST_FP", @"Fast Floating Point",
                @"Starts game threads in the float mode real 32-bit iOS used. "
                "Much faster and cooler; turn off only if a game misbehaves.",
                YES, NO, @"1", @"0"),
            LC32ExactSwitchSetting(@"LC32_JIT_ADAPTIVE", @"Adaptive JIT Launch",
                @"On supported devices, prepares smaller worker caches and learns "
                "from play for later launches. Turn off if a game starts stuttering.",
                YES, NO, @"1", @"0"),
            LC32ChoiceSetting(@"LC32_JIT_TRANSLATIONS", @"Reuse JIT Translations",
                @"Share compiled blocks between game threads. Disk mode also "
                "keeps compiled blocks per game for later launches. Use only with trusted games.",
                @[@[@"Shared memory", NSNull.null], @[@"Memory and disk", @"disk"], @[@"Off", @"0"]]),
            LC32ExactSwitchSetting(@"LC32_LAUNCH_PARALLEL", @"Parallel Cache Loading",
                @"In Memory and disk mode, load saved translations while preparing the JIT. "
                "Turn off to compare startup times.", YES, NO, @"1", @"0"),
            LC32SwitchSetting(@"LC32_JIT_OPT", @"JIT Fast Paths",
                @"Faster translated game code for atomics, NEON/VFP, "
                "register pushes and branches. Turn off only if a game "
                "misbehaves.",
                YES, NO, @"1", @"0"),
            LC32ChoiceSetting(@"LC32_JIT_CACHE_MB", @"JIT Cache Size",
                @"Translated-code cache for each game thread. A bigger cache "
                "can reduce stutter in large games.",
                @[LC32Option(@"Default", NSNull.null, @"32 MB"), @[@"16 MB", @"16"],
                  @[@"64 MB", @"64"], @[@"128 MB", @"128"]]),
        ]),
        LC32Section(LC32SectionKindSettings, @"Compatibility", nil, @[
            LC32SwitchSetting(@"LC32_TRAIT_LAYOUT_FIX",
                @"Legacy Trait Layout Fix",
                @"Ignores iOS trait-change layout triggers on pre-iOS-8 OpenGL "
                "views so appearance updates do not tear down their renderer. "
                "Turn off only for diagnostics.",
                YES, NO, @"1", @"0"),
        ]),
        LC32Section(LC32SectionKindSettings, @"Diagnostics", nil, @[
            LC32ExactSwitchSetting(@"LC32_LAUNCH_PROFILE", @"Launch Profiler",
                @"Log translation, file and rendering times until the first frame or Metal drawable request. "
                "Turn off for timing comparisons.", NO, NO, @"1", nil),
            LC32SwitchSetting(@"LC32_PROFILE", @"Performance Profiler",
                @"Logs where each game thread's time goes every 5 seconds. "
                "Costs a little speed.", NO, NO, @"1", nil),
            LC32SwitchSetting(@"LC32_FPS_LOG", @"Frame Rate Log",
                @"Logs the frame rate every 5 seconds.", NO, YES, @"1", nil),
            LC32SwitchSetting(@"LC32_CRASH_STDERR", @"Crash Reports in Log",
                @"Also writes crash reports to the LiveExec32 log.",
                NO, YES, @"1", nil),
        ]),
    ];
}

/* Every global setting with a row of its own; a game's page offers the same
 * keys, except the diagnostics. */
static NSArray<LC32SettingsSection *> *LC32GlobalSettingSections(void) {
    return [LC32MainSettingSections()
        arrayByAddingObjectsFromArray:LC32AdvancedSettingSections()];
}

/* A game's page: every row is a choice whose first option keeps the global
 * (or IPA) value. */
static NSArray<LC32SettingsSection *> *LC32GameSettingSections(void) {
    NSArray *inherit = @[@"Global", NSNull.null];
    LC32Setting *scale = LC32ScaleSetting(inherit);
    scale.note = @"Default: 2× for most older games, the screen's own scale "
        "for iOS 8+ games.";
    LC32Setting *frameRate = LC32FrameRateSetting(inherit);
    frameRate.note = @"Default: 60 fps (9mm: 120).";
    return @[
        LC32Section(LC32SectionKindSettings, @"Screen", nil, @[
            LC32ShapeSetting(inherit),
            scale,
        ]),
        LC32Section(LC32SectionKindSettings, @"Performance", nil, @[
            frameRate,
            LC32ChoiceSetting(@"LC32_FAST_FP", @"Fast Floating Point",
                @"Turn off only if this game misbehaves with it.",
                @[inherit, @[@"On", @"1"], @[@"Off", @"0"]]),
            LC32ChoiceSetting(@"LC32_JIT_ADAPTIVE", @"Adaptive JIT Launch",
                @"Start with smaller worker caches and learn from play. Some "
                "demanding games always keep the standard allocation.",
                @[inherit, @[@"On", @"1"], @[@"Off", @"0"]]),
            LC32ChoiceSetting(@"LC32_JIT_TRANSLATIONS", @"Reuse JIT Translations",
                @"Disk mode saves compiled blocks for the next launch. "
                "Use only with trusted games.",
                @[inherit, @[@"Shared memory", @"shared"], @[@"Memory and disk", @"disk"], @[@"Off", @"0"]]),
            LC32ChoiceSetting(@"LC32_LAUNCH_PARALLEL", @"Parallel Cache Loading",
                @"Load saved translations during JIT setup in Memory and disk mode.",
                @[inherit, @[@"On", @"1"], @[@"Off", @"0"]]),
            LC32ChoiceSetting(@"LC32_JIT_OPT", @"JIT Fast Paths",
                @"Turn off only if this game misbehaves with them.",
                @[inherit, @[@"On", @"1"], @[@"Off", @"0"]]),
            LC32ChoiceSetting(@"LC32_JIT_CACHE_MB", @"JIT Cache Size",
                @"Translated-code cache for each game thread. A bigger cache "
                "can reduce stutter in large games. Default: 32 MB.",
                @[inherit, @[@"16 MB", @"16"], @[@"32 MB", @"32"],
                  @[@"64 MB", @"64"], @[@"128 MB", @"128"]]),
        ]),
        LC32Section(LC32SectionKindSettings, @"Compatibility", nil, @[
            LC32DeviceModelSetting(),
            LC32ChoiceSetting(@"LC32_TRAIT_LAYOUT_FIX",
                @"Legacy Trait Layout Fix",
                @"Turn off only for diagnostics if this game needs "
                "trait-triggered OpenGL view layout.",
                @[inherit, @[@"On", @"1"], @[@"Off", @"0"]]),
        ]),
    ];
}

static NSString *LC32OptionTitle(LC32Setting *setting, NSString *value) {
    for(NSArray *option in setting.options) {
        id optionValue = option[1];
        if(optionValue != NSNull.null && [optionValue isEqualToString:value]) {
            return option[0];
        }
    }
    if([setting.key isEqualToString:@"LC32_JIT_TRANSLATIONS"] &&
            [value isEqualToString:@"shared"]) {
        return @"Shared memory";
    }
    return value.length ? value : @"(empty)";
}

/* Short form of one per-game value for the games list. */
static NSString *LC32SummaryForGameValue(NSString *key, NSString *value) {
    if([key isEqualToString:@"LC32_ASPECT"]) {
        NSDictionary *names = @{@"auto": @"Automatic shape",
            @"original": @"Original shape", @"3:2": @"3:2", @"wide": @"16:9",
            @"16:9": @"16:9", @"4:3": @"4:3", @"ipad": @"4:3",
            @"fill": @"Full screen", @"native": @"Full screen"};
        return names[value] ?: [@"Shape " stringByAppendingString:value];
    }
    if([key isEqualToString:@"LC32_IPAD_CLASSIC_SCREEN"])
        return [value hasPrefix:@"0"] ? @"Classic iPad screen off"
            : @"Classic iPad screen on";
    if([key isEqualToString:@"LC32_CANVAS_SCALE"])
        return [NSString stringWithFormat:@"Render %@×", value];
    if([key isEqualToString:@"LC32_MAX_FPS"])
        return [value isEqualToString:@"0"] ? @"No FPS cap"
            : [value stringByAppendingString:@" fps"];
    if([key isEqualToString:@"LC32_FAST_FP"])
        return [value hasPrefix:@"0"] ? @"Fast FP off" : @"Fast FP on";
    if([key isEqualToString:@"LC32_JIT_ADAPTIVE"])
        return [value hasPrefix:@"0"] ? @"Adaptive JIT off" : @"Adaptive JIT on";
    if([key isEqualToString:@"LC32_JIT_TRANSLATIONS"]) {
        if([value isEqualToString:@"disk"]) return @"JIT memory and disk";
        return [value isEqualToString:@"shared"] ? @"JIT sharing" : @"JIT reuse off";
    }
    if([key isEqualToString:@"LC32_LAUNCH_PARALLEL"])
        return [value hasPrefix:@"0"] ? @"Parallel loading off" : @"Parallel loading on";
    if([key isEqualToString:@"LC32_JIT_OPT"])
        return [value hasPrefix:@"0"] ? @"JIT fast paths off" : @"JIT fast paths on";
    if([key isEqualToString:@"LC32_JIT_CACHE_MB"])
        return [NSString stringWithFormat:@"JIT %@ MB", value];
    if([key isEqualToString:@"LC32_GUEST_MACHINE"])
        return value.length ? value : @"Real device";
    if([key isEqualToString:@"LC32_TRAIT_LAYOUT_FIX"])
        return [value hasPrefix:@"0"] ? @"Trait layout fix off" : @"Trait layout fix on";
    if([key isEqualToString:@"LC32_SHORT_HOME"])
        return [value hasPrefix:@"0"] ? @"Short home off" : @"Short home on";
    if([key isEqualToString:@"LC32_REMOTEIO_LATENCY_MS"]) {
        if([value caseInsensitiveCompare:@"auto"] == NSOrderedSame ||
                [value caseInsensitiveCompare:@"adaptive"] == NSOrderedSame) {
            return @"Adaptive audio";
        }
        if([value isEqualToString:@"0"] ||
                [value caseInsensitiveCompare:@"off"] == NSOrderedSame) {
            return @"Default audio";
        }
        return [NSString stringWithFormat:@"Audio %@ ms", value];
    }
    if([key isEqualToString:@"LC32_AUDIOQUEUE_SKIP_ACTUAL_START_TIME"])
        return [value hasPrefix:@"0"] ? @"AudioQueue start time on"
            : @"AudioQueue start time off";
    return key;
}

@interface LC32GamesViewController : UITableViewController
- (instancetype)initWithSettingsPath:(NSString *)path;
@end

@implementation LC32SettingsViewController {
    LC32EnvFile *_file;
    NSString *_settingsPath;    // the global LiveExec32.env
    LC32EnvFile *_globalFile;   // game page: the global file, for labels
    LC32GameEntry *_game;       // nil on the global page
    BOOL _advanced;             // the global page's Advanced page
    NSString *_about;
    NSString *_warning;
    NSArray<LC32SettingsSection *> *_sections;
    NSArray<LC32SettingsSection *> *_globalSections;
    NSArray<NSString *> *_otherKeys;
    NSUInteger _gameCount;
}

- (instancetype)initWithSettingsPath:(NSString *)path about:(NSString *)about
        warning:(NSString *)warning {
    if((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _settingsPath = [path copy];
        _file = [[LC32EnvFile alloc] initWithPath:path];
        _about = [about copy];
        _warning = [warning copy];
        _globalSections = LC32GlobalSettingSections();
        NSMutableArray *sections = [NSMutableArray array];
        if(_warning) {
            [sections addObject:LC32Section(LC32SectionKindAbout, nil, nil, nil)];
        }
        [sections addObject:LC32Section(LC32SectionKindGames, @"Games",
            @"Give one game its own screen shape, render scale or "
            "performance settings.", nil)];
        [sections addObjectsFromArray:LC32MainSettingSections()];
        [sections addObject:LC32Section(LC32SectionKindAdvanced, nil,
            @"Changes apply the next time a 32-bit app starts.", nil)];
        _sections = sections;
    }
    return self;
}

/* Shares the main page's file object, so neither page saves over the other's
 * changes with older lines. */
- (instancetype)initAdvancedWithFile:(LC32EnvFile *)file {
    if((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _settingsPath = [file.path copy];
        _file = file;
        _advanced = YES;
        _globalSections = LC32GlobalSettingSections();
        _sections = [LC32AdvancedSettingSections() arrayByAddingObject:
            LC32Section(LC32SectionKindOther, @"Other Variables", nil, nil)];
    }
    return self;
}

- (instancetype)initWithGame:(LC32GameEntry *)game settingsPath:(NSString *)path {
    if((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _settingsPath = [path copy];
        _game = game;
        _file = [[LC32EnvFile alloc] initWithPath:game.settingsPath];
        _file.headerLines = @[
            [NSString stringWithFormat:@"# LiveExec32 settings for %@ (%@).",
                game.displayName, game.bundleIdentifier],
            @"# Read before LiveExec32.env when this app starts; same format."];
        _globalFile = [[LC32EnvFile alloc] initWithPath:path];
        _globalSections = LC32GlobalSettingSections();
        NSMutableArray *sections = [NSMutableArray array];
        [sections addObject:LC32Section(LC32SectionKindAbout, nil, nil, nil)];
        [sections addObjectsFromArray:LC32GameSettingSections()];
        [sections addObject:LC32Section(LC32SectionKindOther,
            @"Other Variables", nil, nil)];
        [sections addObject:LC32Section(LC32SectionKindReset, nil, nil, nil)];
        _sections = sections;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if(_game || _advanced) {
        self.title = _game ? _game.displayName : @"Advanced";
        self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    } else {
        self.title = @"LiveExec32";
        self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
        self.navigationController.navigationBar.prefersLargeTitles = YES;
        UIBarButtonItem *about = [[UIBarButtonItem alloc]
            initWithImage:[UIImage systemImageNamed:@"info.circle"]
            style:UIBarButtonItemStylePlain target:self action:@selector(showAbout:)];
        about.accessibilityLabel = @"About LiveExec32";
        self.navigationItem.rightBarButtonItem = about;
    }
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"cell"];
    [self.tableView registerClass:LC32SettingCell.class forCellReuseIdentifier:@"setting"];
    [self reloadSettings];
    // The file may be edited in the Files app while LiveExec32 is open.
    [NSNotificationCenter.defaultCenter addObserver:self
        selector:@selector(reloadSettings)
        name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if(!_game && !_advanced) {
        _gameCount = [LC32GameLibrary gamesForSettingsPath:_settingsPath].count;
        [self.tableView reloadData];
    }
}

- (void)showAbout:(UIBarButtonItem *)item {
    LC32InfoViewController *info = [[LC32InfoViewController alloc]
        initWithTitle:@"About LiveExec32" text:LC32ExplanationText(_about, nil, nil)];
    info.popoverPresentationController.barButtonItem = item;
    [self presentViewController:info animated:YES completion:nil];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)reloadSettings {
    // Reloading reuses the row an open explanation points at.
    if([self.presentedViewController isKindOfClass:LC32InfoViewController.class]) {
        [self dismissViewControllerAnimated:NO completion:nil];
    }
    [_file reload];
    [_globalFile reload];
    [self rebuildOtherKeys];
    [self.tableView reloadData];
}

- (NSArray<LC32Setting *> *)managedSettings {
    // Global settings have rows on two pages; neither's are "other" variables.
    NSMutableArray<LC32Setting *> *settings = [NSMutableArray array];
    for(LC32SettingsSection *section in _game ? _sections : _globalSections) {
        [settings addObjectsFromArray:section.settings];
    }
    return settings;
}

- (void)rebuildOtherKeys {
    NSMutableSet<NSString *> *managed = [NSMutableSet set];
    for(LC32Setting *setting in [self managedSettings]) [managed addObject:setting.key];
    NSMutableArray<NSString *> *other = [NSMutableArray array];
    for(NSString *key in _file.keys) {
        if(![managed containsObject:key]) [other addObject:key];
    }
    _otherKeys = other;
}

- (void)commit {
    NSError *error = nil;
    if(![_file save:&error]) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"Could Not Save"
            message:error.localizedDescription ?: _file.path
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [_file reload];
    }
    [self rebuildOtherKeys];
    [self.tableView reloadData];
}

#pragma mark Setting state

- (BOOL)isOn:(LC32Setting *)setting inFile:(LC32EnvFile *)file {
    if(![file isEnabled:setting.key]) return setting.defaultOn;
    if(setting.presenceOnly) return YES;
    NSString *value = [file valueForKey:setting.key];
    if(setting.exactOn) return [value isEqualToString:setting.onValue];
    return value.length > 0 && ![value hasPrefix:@"0"];
}

- (void)setSetting:(LC32Setting *)setting on:(BOOL)on {
    if(on == setting.defaultOn) {
        // The runtime default needs no line; keep the old one switched off.
        [_file disableKey:setting.key];
    } else {
        [_file setValue:(on ? setting.onValue : setting.offValue)
            forKey:setting.key enabled:YES];
    }
    [self commit];
}

- (nullable NSString *)choiceValue:(LC32Setting *)setting {
    return [_file isEnabled:setting.key] ? [_file valueForKey:setting.key] : nil;
}

- (nullable LC32Setting *)globalSettingForKey:(NSString *)key {
    for(LC32SettingsSection *section in _globalSections) {
        for(LC32Setting *setting in section.settings) {
            if([setting.key isEqualToString:key]) return setting;
        }
    }
    return nil;
}

/* What a game gets for a key it does not set itself: the IPA's own value,
 * else the global page's. */
- (NSString *)inheritedTitle:(LC32Setting *)setting {
    NSString *shipped = _game.bundleEnvironment[setting.key];
    if(shipped) {
        return [NSString stringWithFormat:@"From IPA: %@",
            LC32OptionTitle(setting, shipped)];
    }
    const char *builtin = LC32BuiltinGameSettingValue(
        _game.bundleIdentifier.UTF8String, setting.key.UTF8String);
    if(builtin) {
        return [NSString stringWithFormat:@"Built-in: %@",
            LC32OptionTitle(setting, @(builtin))];
    }
    LC32Setting *global = [self globalSettingForKey:setting.key];
    if(!global) {
        if([_globalFile isEnabled:setting.key]) {
            return [NSString stringWithFormat:@"Global: %@",
                LC32OptionTitle(setting, [_globalFile valueForKey:setting.key])];
        }
        return setting.options.firstObject.firstObject;
    }
    NSString *title;
    if(global.kind == LC32SettingKindSwitch) {
        if([setting.key isEqualToString:@"LC32_ASPECT"]) {
            // The global page only switches "original"; the file may say more.
            NSString *value = [_globalFile isEnabled:setting.key]
                ? [_globalFile valueForKey:setting.key] : nil;
            title = value.length ? LC32OptionTitle(setting, value) : @"Automatic";
        } else {
            title = [self isOn:global inFile:_globalFile] ? @"On" : @"Off";
        }
    } else {
        NSString *value = [_globalFile isEnabled:global.key]
            ? [_globalFile valueForKey:global.key] : nil;
        title = value ? LC32OptionTitle(global, value) : global.options[0][0];
    }
    return [NSString stringWithFormat:@"Global: %@", title];
}

- (NSArray<NSArray *> *)optionsForSetting:(LC32Setting *)setting {
    if(!_game) return setting.options;
    NSMutableArray<NSArray *> *options = [setting.options mutableCopy];
    for(NSUInteger i = 0; i < options.count; i++) {
        if(options[i][1] == NSNull.null) {
            // A description is about the option's own title.
            NSString *title = [self inheritedTitle:setting];
            if(![title isEqualToString:options[i][0]])
                options[i] = @[title, NSNull.null];
        }
    }
    return options;
}

- (NSString *)choiceTitle:(LC32Setting *)setting {
    NSString *value = [self choiceValue:setting];
    for(NSArray *option in [self optionsForSetting:setting]) {
        id optionValue = option[1];
        if(optionValue == NSNull.null ? value == nil : [optionValue isEqualToString:value]) {
            return option[0];
        }
    }
    if(!_game && value != nil) return LC32OptionTitle(setting, value);
    return value.length ? value : @"(empty)";
}

#pragma mark Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)_sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)index {
    LC32SettingsSection *section = _sections[(NSUInteger)index];
    switch(section.kind) {
    case LC32SectionKindAbout:
    case LC32SectionKindGames:
    case LC32SectionKindAdvanced:
    case LC32SectionKindReset:
        return 1;
    case LC32SectionKindSettings:
        return (NSInteger)section.settings.count;
    case LC32SectionKindOther:
        return (NSInteger)_otherKeys.count + 1;
    }
    return 0;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)index {
    return _sections[(NSUInteger)index].title;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)index {
    LC32SettingsSection *section = _sections[(NSUInteger)index];
    if(section.kind == LC32SectionKindReset) {
        return [NSString stringWithFormat:@"Saved to LiveExec32-Games/%@.env "
            "in LiveContainer's folder. Changes apply the next time this app "
            "starts.", _game.folderName];
    }
    if(section.kind != LC32SectionKindOther) return section.footer;
    if(_game) {
        return @"Any LC32_ variable can be set for this game alone; it wins "
            "over the same variable in LiveExec32.env.";
    }
    NSString *location = getenv("LC_HOME_PATH") ?
        (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad
            ? @"LiveExec32.env in LiveContainer's folder (Files app: On My "
                "iPad > LiveContainer)"
            : @"LiveExec32.env in LiveContainer's folder (Files app: On My "
                "iPhone > LiveContainer)") : _file.path;
    return [NSString stringWithFormat:
        @"Any LC32_ variable can be added here. Switch one off to keep it in "
        "the file without using it; swipe to delete.\n\n"
        "Saved to %@. Changes apply the next time a 32-bit app starts.",
        location];
}

- (UITableViewCell *)aboutCell:(UITableViewCell *)cell {
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.secondaryTextProperties.numberOfLines = 0;
    content.textProperties.numberOfLines = 0;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if(!_game) {
        content.text = _warning;
        content.image = [UIImage systemImageNamed:@"exclamationmark.triangle.fill"];
        content.imageProperties.tintColor = UIColor.systemOrangeColor;
        cell.contentConfiguration = content;
        return cell;
    }
    content.text = _game.displayName;
    content.textProperties.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    NSMutableString *detail = [NSMutableString stringWithFormat:@"%@ · %@\n%@",
        _game.bundleIdentifier, [_game sdkDescription],
        [_game originalShapeDescription]];
    if(_game.bundleEnvironment.count) {
        NSMutableArray<NSString *> *pairs = [NSMutableArray array];
        for(NSString *key in [_game.bundleEnvironment.allKeys
                sortedArrayUsingSelector:@selector(compare:)]) {
            [pairs addObject:[NSString stringWithFormat:@"%@=%@", key,
                _game.bundleEnvironment[key]]];
        }
        [detail appendFormat:@"\nThis IPA sets %@ unless overridden here.",
            [pairs componentsJoinedByString:@", "]];
    }
    content.secondaryText = detail;
    if(_game.icon) {
        content.image = _game.icon;
        content.imageProperties.maximumSize = CGSizeMake(57, 57);
        content.imageProperties.cornerRadius = 12;
    }
    cell.contentConfiguration = content;
    return cell;
}

- (UITableViewCell *)settingCell:(LC32Setting *)setting
        atIndexPath:(NSIndexPath *)indexPath {
    LC32SettingCell *cell = [self.tableView
        dequeueReusableCellWithIdentifier:@"setting" forIndexPath:indexPath];
    __weak typeof(self) weakSelf = self;
    cell.onInfo = ^(UIButton *button) {
        typeof(self) strongSelf = weakSelf;
        if(!strongSelf) return;
        LC32InfoViewController *info = [[LC32InfoViewController alloc]
            initWithTitle:setting.title text:LC32SettingExplanation(setting,
                [strongSelf optionsForSetting:setting])];
        info.popoverPresentationController.sourceView = button;
        info.popoverPresentationController.sourceRect = button.bounds;
        [strongSelf presentViewController:info animated:YES completion:nil];
    };
    if(setting.kind == LC32SettingKindChoice) {
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        [cell setTitle:setting.title value:[self choiceTitle:setting]];
        return cell;
    }
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *toggle = [UISwitch new];
    toggle.on = [self isOn:setting inFile:_file];
    toggle.accessibilityLabel = setting.title;
    [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
        [weakSelf setSetting:setting on:((UISwitch *)action.sender).on];
    }] forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    [cell setTitle:setting.title value:nil];
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
        cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    LC32SettingsSection *section = _sections[(NSUInteger)indexPath.section];
    if(section.kind == LC32SectionKindSettings) {
        return [self settingCell:section.settings[(NSUInteger)indexPath.row]
            atIndexPath:indexPath];
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"
        forIndexPath:indexPath];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.secondaryTextProperties.numberOfLines = 0;

    switch(section.kind) {
    case LC32SectionKindAbout:
        return [self aboutCell:cell];
    case LC32SectionKindGames:
        content = UIListContentConfiguration.valueCellConfiguration;
        content.text = @"Per-Game Settings";
        content.secondaryText = [NSString stringWithFormat:@"%lu",
            (unsigned long)_gameCount];
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    case LC32SectionKindAdvanced:
        content = UIListContentConfiguration.valueCellConfiguration;
        content.text = @"Advanced";
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    case LC32SectionKindReset:
        content = cell.defaultContentConfiguration;
        content.text = @"Reset to Global Settings";
        content.textProperties.color = UIColor.systemRedColor;
        content.textProperties.alignment = UIListContentTextAlignmentCenter;
        cell.contentConfiguration = content;
        return cell;
    case LC32SectionKindOther:
    case LC32SectionKindSettings:
        break;
    }

    if((NSUInteger)indexPath.row == _otherKeys.count) {
        content = cell.defaultContentConfiguration;
        content.text = @"Add Variable…";
        content.textProperties.color = self.view.tintColor;
        cell.contentConfiguration = content;
        return cell;
    }
    NSString *key = _otherKeys[(NSUInteger)indexPath.row];
    NSString *value = [_file valueForKey:key];
    content.text = key;
    content.textProperties.font = [UIFont monospacedSystemFontOfSize:
        [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline].pointSize
        weight:UIFontWeightRegular];
    content.secondaryText = value.length ? value : @"(empty)";
    cell.contentConfiguration = content;
    UISwitch *toggle = [UISwitch new];
    toggle.on = [_file isEnabled:key];
    toggle.accessibilityLabel = key;
    __weak typeof(self) weakSelf = self;
    [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
        typeof(self) strongSelf = weakSelf;
        if(!strongSelf) return;
        UISwitch *sender = (UISwitch *)action.sender;
        if(sender.on) {
            [strongSelf->_file setValue:[strongSelf->_file valueForKey:key] ?: @""
                forKey:key enabled:YES];
        } else {
            [strongSelf->_file disableKey:key];
        }
        [strongSelf commit];
    }] forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    LC32SettingsSection *section = _sections[(NSUInteger)indexPath.section];
    switch(section.kind) {
    case LC32SectionKindAbout:
        return;
    case LC32SectionKindGames:
        [self.navigationController pushViewController:
            [[LC32GamesViewController alloc] initWithSettingsPath:_settingsPath]
            animated:YES];
        return;
    case LC32SectionKindAdvanced:
        [self.navigationController pushViewController:
            [[LC32SettingsViewController alloc] initAdvancedWithFile:_file]
            animated:YES];
        return;
    case LC32SectionKindReset:
        [self confirmReset];
        return;
    case LC32SectionKindOther: {
        NSString *key = (NSUInteger)indexPath.row < _otherKeys.count ?
            _otherKeys[(NSUInteger)indexPath.row] : nil;
        [self editVariable:key];
        return;
    }
    case LC32SectionKindSettings:
        break;
    }
    LC32Setting *setting = section.settings[(NSUInteger)indexPath.row];
    if(setting.kind != LC32SettingKindChoice) return;
    LC32ChoiceViewController *choice = [[LC32ChoiceViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
    choice.setting = setting;
    choice.options = [self optionsForSetting:setting];
    choice.currentValue = [self choiceValue:setting];
    __weak typeof(self) weakSelf = self;
    choice.onSelect = ^(NSString *value) {
        typeof(self) strongSelf = weakSelf;
        if(!strongSelf) return;
        if(value) {
            [strongSelf->_file setValue:value forKey:setting.key enabled:YES];
        } else if(strongSelf->_game) {
            // A game page keeps no switched-off lines: unset means inherit.
            [strongSelf->_file removeKey:setting.key];
        } else {
            [strongSelf->_file disableKey:setting.key];
        }
        [strongSelf commit];
    };
    [self.navigationController pushViewController:choice animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return _sections[(NSUInteger)indexPath.section].kind == LC32SectionKindOther &&
        (NSUInteger)indexPath.row < _otherKeys.count;
}

- (void)tableView:(UITableView *)tableView
        commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
        forRowAtIndexPath:(NSIndexPath *)indexPath {
    if(editingStyle != UITableViewCellEditingStyleDelete) return;
    [_file removeKey:_otherKeys[(NSUInteger)indexPath.row]];
    [self commit];
}

- (void)confirmReset {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Reset to Global Settings?"
        message:[NSString stringWithFormat:@"Removes every setting made for "
            "%@ alone. Values its IPA sets still apply.", _game.displayName]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        typeof(self) strongSelf = weakSelf;
        if(!strongSelf) return;
        [NSFileManager.defaultManager removeItemAtPath:strongSelf->_file.path
            error:nil];
        [strongSelf reloadSettings];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark Add / edit

- (void)editVariable:(nullable NSString *)existingKey {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:existingKey ? @"Edit Variable" : @"Add Variable"
        message:@"Name must start with LC32_. The variable is switched on when saved."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"LC32_NAME";
        field.text = existingKey ?: @"LC32_";
        field.keyboardType = UIKeyboardTypeASCIICapable;
        field.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
        field.font = [UIFont monospacedSystemFontOfSize:UIFont.systemFontSize
            weight:UIFontWeightRegular];
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"value";
        field.text = existingKey ? [self->_file valueForKey:existingKey] : @"1";
        field.keyboardType = UIKeyboardTypeASCIICapable;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.spellCheckingType = UITextSpellCheckingTypeNo;
        field.font = [UIFont monospacedSystemFontOfSize:UIFont.systemFontSize
            weight:UIFontWeightRegular];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Save"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        typeof(self) strongSelf = weakSelf;
        if(!strongSelf) return;
        NSCharacterSet *spaces = NSCharacterSet.whitespaceCharacterSet;
        NSString *key = [[weakAlert.textFields[0].text
            stringByTrimmingCharactersInSet:spaces] uppercaseString];
        NSString *value = [weakAlert.textFields[1].text
            stringByTrimmingCharactersInSet:spaces] ?: @"";
        if(![LC32EnvFile isValidKey:key] || ![LC32EnvFile isValidValue:value]) {
            UIAlertController *invalid = [UIAlertController
                alertControllerWithTitle:@"Not Saved"
                message:@"Use a name like LC32_MAX_FPS (capital letters, digits "
                    "and _) and a value without # or line breaks."
                preferredStyle:UIAlertControllerStyleAlert];
            [invalid addAction:[UIAlertAction actionWithTitle:@"OK"
                style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:invalid animated:YES completion:nil];
            return;
        }
        if(existingKey && ![existingKey isEqualToString:key]) {
            [strongSelf->_file removeKey:existingKey];
        }
        [strongSelf->_file setValue:value forKey:key enabled:YES];
        [strongSelf commit];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Games

@implementation LC32GamesViewController {
    NSString *_settingsPath;
    NSArray<LC32GameEntry *> *_games;
}

- (instancetype)initWithSettingsPath:(NSString *)path {
    if((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _settingsPath = [path copy];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Per-Game Settings";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"game"];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _games = [LC32GameLibrary gamesForSettingsPath:_settingsPath];
    [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_games.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if(!_games.count) {
        return @"No 32-bit apps found in LiveContainer's Applications folder "
            "(the one LiveExec32 is installed in).";
    }
    return @"32-bit apps installed next to LiveExec32. Settings made here "
        "apply to that app only and win over the main page.";
}

- (NSString *)summaryForGame:(LC32GameEntry *)game {
    LC32EnvFile *file = [[LC32EnvFile alloc] initWithPath:game.settingsPath];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for(NSString *key in file.keys) {
        if(![file isEnabled:key]) continue;
        [parts addObject:LC32SummaryForGameValue(key, [file valueForKey:key])];
    }
    for(NSString *key in game.bundleEnvironment) {
        if([file isEnabled:key]) continue;
        [parts addObject:[NSString stringWithFormat:@"IPA: %@",
            LC32SummaryForGameValue(key, game.bundleEnvironment[key])]];
    }
    for(unsigned i = 0; i < sizeof(LC32BuiltinGameSettings) /
            sizeof(LC32BuiltinGameSettings[0]); i++) {
        const LC32BuiltinGameSetting *builtin = &LC32BuiltinGameSettings[i];
        NSString *key = @(builtin->key);
        if([key isEqualToString:@"LC32_IPAD_CLASSIC_SCREEN"] &&
                UIDevice.currentDevice.userInterfaceIdiom !=
                    UIUserInterfaceIdiomPad) {
            continue;
        }
        if(![game.bundleIdentifier isEqualToString:@(builtin->bundleIdentifier)] ||
                [file isEnabled:key] || game.bundleEnvironment[key]) continue;
        [parts addObject:[NSString stringWithFormat:@"Built-in: %@",
            LC32SummaryForGameValue(key, @(builtin->value))]];
    }
    return parts.count ? [parts componentsJoinedByString:@" · "]
        : @"Global settings";
}

- (UITableViewCell *)tableView:(UITableView *)tableView
        cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"game"
        forIndexPath:indexPath];
    LC32GameEntry *game = _games[(NSUInteger)indexPath.row];
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    content.text = game.displayName;
    content.secondaryText = [self summaryForGame:game];
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.image = game.icon ?: [UIImage systemImageNamed:@"gamecontroller"];
    content.imageProperties.maximumSize = CGSizeMake(40, 40);
    content.imageProperties.reservedLayoutSize = CGSizeMake(40, 40);
    content.imageProperties.cornerRadius = 9;
    cell.contentConfiguration = content;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    LC32SettingsViewController *settings = [[LC32SettingsViewController alloc]
        initWithGame:_games[(NSUInteger)indexPath.row] settingsPath:_settingsPath];
    [self.navigationController pushViewController:settings animated:YES];
}

@end
