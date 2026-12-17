/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/*
 * DLProbeApp.m — DaguLab App-0: one screen, three blocks, pure numbers, dark.
 *
 * Block 1  hardware data at 1 Hz. The primary source is
 *          sysctlbyname("kern.hw_mon_read") read in two passes (ask for the size, then read
 *          into exactly that buffer); the kernel serialises every registered node as
 *          "path\tgroup\tunit\tvalue\n" and this file keeps the unit column, so the numbers
 *          are converted from what the kernel actually declares (mC -> °C, Pa -> hPa,
 *          nT -> µT, 0.1C -> °C) instead of from an assumption baked into the app.
 *          When the sysctl is refused (EPERM under the sandbox, ENOENT on a kernel without
 *          HWMonitor) the exact errno is shown and the probe automatically falls back to
 *          http://127.0.0.1:8766/api/nodes, whose "nodes" array (or "map" object) carries the
 *          same paths. Nothing is faked: a node the kernel did not publish renders as "—".
 *
 * Block 2  the native CoreMotion frameworks: CMMotionManager accel/gyro/magnetometer at
 *          20 Hz into a 5 Hz UI refresh, plus CMAltimeter (relative altitude / pressure)
 *          when isRelativeAltitudeAvailable. Collection stops when the app backgrounds.
 *
 * Block 3  native backlight: UIScreen.mainScreen.brightness as a number plus a UISlider that
 *          writes it straight back.
 *
 * Style rules for this file: no third-party code, no asset catalogs, no storyboards, no
 * private API. Everything is built in code so the product is one arm64 MH_EXECUTE plus one
 * generated PNG, and the CDHash stays a pure function of these sources.
 */
#import "DLProbeApp.h"

#import <CoreMotion/CoreMotion.h>

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

/* ------------------------------------------------------------------- palette --- */
/* Dark to the point of being boring: the screen is a data readout, not a demo. */
enum {
    kColorBackground = 0x0B1017,
    kColorCard       = 0x121A24,
    kColorEdge       = 0x1F2C3A,
    kColorText       = 0xE8EFF7,
    kColorDim        = 0x76889C,
    kColorAccent     = 0x54C7FF,
    kColorWarn       = 0xFFB020,
    kColorError      = 0xFF6B6B,
};

static UIColor *DLRGB(uint32_t rgb)
{
    return [UIColor colorWithRed:(CGFloat)((rgb >> 16) & 0xFFu) / 255.0
                           green:(CGFloat)((rgb >> 8) & 0xFFu) / 255.0
                            blue:(CGFloat)(rgb & 0xFFu) / 255.0
                           alpha:1.0];
}

static UIFont *DLMono(CGFloat size, UIFontWeight weight)
{
    return [UIFont monospacedDigitSystemFontOfSize:size weight:weight];
}

/* CGRectZero is a CoreGraphics data symbol and UIKit does not re-export CoreGraphics on
 * iPhoneOS; the pinned link line for this product is UIKit + Foundation + CoreMotion only, so
 * the empty rect is built locally (CGRectMake is inline and needs no library). */
static CGRect DLZero(void)
{
    return CGRectMake(0.0, 0.0, 0.0, 0.0);
}

/* --------------------------------------------------------------------- units --- */
/* One rule per unit string the dagu HWMonitor actually publishes today
 * (package/core/Common/hwmonitor + package/drivers/Sensors + package/drivers/Power).
 * An unknown unit is not guessed at: the number is printed 1:1 with the unit text appended,
 * which makes a newly added node visibly unconverted instead of silently mis-scaled. */
typedef struct {
    const char *unit;
    double scale;
    const char *suffix;
} DLUnitRule;

static const DLUnitRule kUnitRules[] = {
    { "mC",   0.001, "°C"  },   /* tsens / adc5: milli-degree C            */
    { "0.1C", 0.1,   "°C"  },   /* power.battery.temp_deci_c               */
    { "C",    1.0,   "°C"  },
    { "Pa",   0.01,  "hPa" },   /* sensor.baro.pa                          */
    { "nT",   0.001, "µT"  },   /* sensor.mag.vec ("x,y,z")                */
    { "lux",  1.0,   "lx"  },
    { "%",    1.0,   "%"   },
    { "mV",   1.0,   "mV"  },
    { "mA",   1.0,   "mA"  },
    { "count", 1.0,  ""    },
    { "",     1.0,   ""    },
};

static const DLUnitRule *DLUnitRuleFor(NSString *unit)
{
    const char *name = unit.UTF8String;
    if (name == NULL) name = "";
    for (size_t i = 0; i < (sizeof(kUnitRules) / sizeof(kUnitRules[0])); ++i) {
        if (strcmp(kUnitRules[i].unit, name) == 0) return &kUnitRules[i];
    }
    return NULL;
}

static BOOL DLScanDouble(NSString *text, double *out)
{
    NSScanner *scanner = [NSScanner scannerWithString:text];
    double value = 0.0;
    if (![scanner scanDouble:&value]) return NO;
    if (!scanner.isAtEnd) return NO;
    if (out != NULL) *out = value;
    return YES;
}

/* Sub-1 scales (milli/deci units) keep one decimal; integral units drop it. */
static NSString *DLFormatScaled(double raw, double scale, NSString *suffix)
{
    NSString *number = (scale < 1.0) ? [NSString stringWithFormat:@"%.1f", raw * scale]
                                     : [NSString stringWithFormat:@"%.0f", raw * scale];
    return (suffix.length > 0) ? [number stringByAppendingString:suffix] : number;
}

/* Text -> display string. nil means "the kernel has no value for this node". */
static NSString *DLFormatValue(NSString *raw, NSString *unit)
{
    NSString *text = [raw stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0 || [text isEqualToString:@"-"]) return nil;   /* "-" = never published */

    const DLUnitRule *rule = DLUnitRuleFor(unit);
    const double scale = (rule != NULL) ? rule->scale : 1.0;
    NSString *suffix = (rule != NULL) ? [NSString stringWithUTF8String:rule->suffix]
                                      : (unit.length > 0 ? unit : @"");

    double value = 0.0;
    if (DLScanDouble(text, &value)) return DLFormatScaled(value, scale, suffix);

    /* Vector node (sensor.mag.vec is "x,y,z"): scale every component, keep it one line. */
    NSArray<NSString *> *parts = [text componentsSeparatedByString:@","];
    if (parts.count > 1) {
        NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:parts.count];
        for (NSString *part in parts) {
            NSString *piece = [part stringByTrimmingCharactersInSet:
                                  [NSCharacterSet whitespaceCharacterSet]];
            double component = 0.0;
            [out addObject:DLScanDouble(piece, &component) ? DLFormatScaled(component, scale, @"")
                                                           : piece];
        }
        NSString *joined = [out componentsJoinedByString:@", "];
        return (suffix.length > 0) ? [joined stringByAppendingString:suffix] : joined;
    }
    return (suffix.length > 0) ? [text stringByAppendingString:suffix] : text;
}

/* A hall switch is 0/1 in the registry; the digit alone does not say what the lid is doing. */
static NSString *DLNodeText(NSString *path, NSString *raw, NSString *unit)
{
    if ([path isEqualToString:@"sensor.hall.lid"]) {
        if ([raw isEqualToString:@"0"]) return @"0 开";
        if ([raw isEqualToString:@"1"]) return @"1 闭";
    }
    return DLFormatValue(raw, unit);
}

static NSString *DLErrnoName(int error)
{
    if (error == 0) return @"OK";
    const char *name = strerror(error);
    return (name != NULL) ? [NSString stringWithUTF8String:name] : @"?";
}

/* --------------------------------------------------- kern.hw_mon_read (sysctl) --- */
/* Two passes, as nominally required: pass 1 asks the kernel for the byte count
 * (oldp == NULL), pass 2 reads into a buffer of exactly that size. The handler caps its
 * output at 64 KiB, so the size query is also the natural upper bound check. */
static NSString *DLReadHwMonText(int *errorOut)
{
    static const char kName[] = "kern.hw_mon_read";

    size_t length = 0;
    if (sysctlbyname(kName, NULL, &length, NULL, 0) != 0) {
        *errorOut = errno;
        return nil;
    }
    if (length == 0) {
        *errorOut = 0;
        return @"";
    }
    if (length > (size_t)(64u * 1024u)) {
        *errorOut = EOVERFLOW;
        return nil;
    }
    char *buffer = malloc(length + 1u);
    if (buffer == NULL) {
        *errorOut = ENOMEM;
        return nil;
    }
    if (sysctlbyname(kName, buffer, &length, NULL, 0) != 0) {
        *errorOut = errno;
        free(buffer);
        return nil;
    }
    buffer[length] = '\0';
    NSString *text = [[NSString alloc] initWithBytes:buffer length:length encoding:NSUTF8StringEncoding];
    free(buffer);
    if (text == nil) {
        *errorOut = EILSEQ;
        return nil;
    }
    *errorOut = 0;
    return text;
}

/* "path\tgroup\tunit\tvalue\n" -> path => {group, unit, value}. read has exactly four columns;
 * the kernel TSV-escapes control characters inside values, and no node this screen shows can
 * contain one (the vectors are "x,y,z"), so no unescaping pass is needed here. */
static NSDictionary<NSString *, NSDictionary *> *DLParseHwMonText(NSString *text)
{
    NSMutableDictionary<NSString *, NSDictionary *> *nodes = [NSMutableDictionary dictionary];
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    for (NSString *line in lines) {
        if (line.length == 0) continue;
        NSArray<NSString *> *fields = [line componentsSeparatedByString:@"\t"];
        if (fields.count < 4) continue;
        nodes[fields[0]] = @{ @"group": fields[1], @"unit": fields[2], @"value": fields[3] };
    }
    return nodes;
}

/* ------------------------------------------------- http://127.0.0.1:8766/api/nodes --- */
static NSString *DLJSONText(id value)
{
    if ([value isKindOfClass:[NSString class]]) return (NSString *)value;
    if ([value isKindOfClass:[NSNumber class]]) {
        const double number = [(NSNumber *)value doubleValue];
        if (number == (double)(long long)number) {
            return [NSString stringWithFormat:@"%lld", (long long)number];
        }
        return [NSString stringWithFormat:@"%.2f", number];
    }
    return (value != nil) ? [value description] : nil;
}

/* Prefer "nodes" (it carries the unit column, same contract as the sysctl); fall back to the
 * "map" object of path => value when the peer only serves that shape. */
static NSDictionary<NSString *, NSDictionary *> *DLParseNodesJSON(NSData *data)
{
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![root isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *object = (NSDictionary *)root;
    NSMutableDictionary<NSString *, NSDictionary *> *nodes = [NSMutableDictionary dictionary];

    id list = object[@"nodes"];
    if ([list isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)list) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *node = (NSDictionary *)item;
            NSString *path = node[@"path"];
            NSString *value = DLJSONText(node[@"value"]);
            if (![path isKindOfClass:[NSString class]] || value == nil) continue;
            id unit = node[@"unit"];
            nodes[path] = @{ @"unit": [unit isKindOfClass:[NSString class]] ? (NSString *)unit : @"",
                             @"value": value };
        }
    }
    if (nodes.count == 0) {
        id map = object[@"map"];
        if ([map isKindOfClass:[NSDictionary class]]) {
            for (NSString *path in (NSDictionary *)map) {
                NSString *value = DLJSONText(((NSDictionary *)map)[path]);
                if (value == nil) continue;
                nodes[path] = @{ @"unit": @"", @"value": value };
            }
        }
    }
    return (nodes.count > 0) ? nodes : nil;
}

/* ---------------------------------------------------------------------- card --- */
@interface DLCard : UIView
@property (nonatomic, copy, readonly) NSString *nodePath;
- (instancetype)initWithCaption:(NSString *)caption path:(NSString *)path;
- (void)showValue:(NSString *)value;
- (void)showRaw:(NSString *)raw unit:(NSString *)unit;
@end

@implementation DLCard {
    UILabel *_captionLabel;
    UILabel *_valueLabel;
}

- (instancetype)initWithCaption:(NSString *)caption path:(NSString *)path
{
    self = [super initWithFrame:DLZero()];
    if (self == nil) return nil;
    _nodePath = [path copy];

    self.backgroundColor = DLRGB(kColorCard);
    self.layer.cornerRadius = 8.0;
    self.layer.borderWidth = 1.0;
    self.layer.borderColor = DLRGB(kColorEdge).CGColor;
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _captionLabel = [[UILabel alloc] initWithFrame:DLZero()];
    _captionLabel.text = caption;
    _captionLabel.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightMedium];
    _captionLabel.textColor = DLRGB(kColorDim);
    _captionLabel.adjustsFontSizeToFitWidth = YES;
    _captionLabel.minimumScaleFactor = 0.7;

    _valueLabel = [[UILabel alloc] initWithFrame:DLZero()];
    _valueLabel.text = @"—";
    _valueLabel.font = DLMono(17.0, UIFontWeightSemibold);
    _valueLabel.textColor = DLRGB(kColorText);
    _valueLabel.adjustsFontSizeToFitWidth = YES;
    _valueLabel.minimumScaleFactor = 0.45;
    _valueLabel.lineBreakMode = NSLineBreakByClipping;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ _captionLabel, _valueLabel ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 1.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:9.0],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-9.0],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:6.0],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-6.0],
    ]];
    return self;
}

- (void)showValue:(NSString *)value
{
    _valueLabel.text = (value.length > 0) ? value : @"—";
}

- (void)showRaw:(NSString *)raw unit:(NSString *)unit
{
    [self showValue:DLNodeText(self.nodePath, raw, unit)];
}

@end

/* ------------------------------------------------------------------- the screen --- */
typedef NS_ENUM(NSInteger, DLSource) {
    DLSourceNone = 0,
    DLSourceSysctl,
    DLSourceHTTP,
    DLSourceError,
};

static NSString *const kFallbackURL = @"http://127.0.0.1:8766/api/nodes";
static const NSTimeInterval kMotionInterval = 0.05;   /* 20 Hz */
static const NSTimeInterval kMotionUIInterval = 0.2;  /* 5 Hz UI */

@interface DLProbeViewController : UIViewController
@end

@implementation DLProbeViewController {
    UIStackView *_root;
    UILabel *_sourceLabel;

    NSMutableArray<DLCard *> *_cards;          /* every card bound to a kernel node */
    DLCard *_accelCard;
    DLCard *_gyroCard;
    DLCard *_magCard;
    DLCard *_altimeterCard;
    UILabel *_availabilityLabel;

    UILabel *_brightnessLabel;
    UISlider *_brightnessSlider;

    dispatch_queue_t _hwQueue;
    NSTimer *_hwTimer;
    NSTimer *_motionTimer;
    CMMotionManager *_motion;
    CMAltimeter *_altimeter;
    NSOperationQueue *_motionQueue;
    NSURLSession *_session;

    /* Latest CoreMotion samples. arm64 makes an aligned 64-bit load/store atomic, and the
     * reader only formats a value for the screen: no comparison, no control flow on it. */
    double _accel[3];
    double _gyro[3];
    double _mag[3];
    double _pressureKPa;
    double _relativeAltitudeM;
    BOOL _haveAccel;
    BOOL _haveGyro;
    BOOL _haveMag;
    BOOL _haveAlt;
    BOOL _altimeterRunning;     /* CMAltimeter has no isRelativeAltitudeActive; track it here */

    DLSource _source;
    int _lastErrno;
    NSUInteger _nodeCount;
    BOOL _httpHealthy;
    BOOL _httpInFlight;
}

/* ---------------------------------------------------------------- construction --- */
- (void)loadView
{
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:DLZero()];
    scroll.backgroundColor = DLRGB(kColorBackground);
    scroll.alwaysBounceVertical = YES;
    self.view = scroll;

    _cards = [NSMutableArray array];

    UIStackView *root = [[UIStackView alloc] initWithFrame:DLZero()];
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 8.0;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:root];
    _root = root;

    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:16.0],
        [root.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-16.0],
        [root.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:12.0],
        [root.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-20.0],
        [root.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32.0],
    ]];

    [self buildHeader];
    [self buildHardwareSection];
    [self buildMotionSection];
    [self buildBrightnessSection];
}

- (void)buildHeader
{
    UILabel *title = [[UILabel alloc] initWithFrame:DLZero()];
    title.text = @"DaguLab App-0";
    title.font = [UIFont systemFontOfSize:21.0 weight:UIFontWeightBold];
    title.textColor = DLRGB(kColorAccent);

    UILabel *identity = [[UILabel alloc] initWithFrame:DLZero()];
    identity.text = [NSString stringWithFormat:@"uid=%u euid=%u pid=%d",
                     (unsigned)getuid(), (unsigned)geteuid(), (int)getpid()];
    identity.font = DLMono(11.0, UIFontWeightRegular);
    identity.textColor = DLRGB(kColorDim);
    identity.textAlignment = NSTextAlignmentRight;
    identity.adjustsFontSizeToFitWidth = YES;
    identity.minimumScaleFactor = 0.6;

    UIView *titleRow = [[UIView alloc] initWithFrame:DLZero()];
    for (UILabel *label in @[ title, identity ]) {
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [titleRow addSubview:label];
    }
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:titleRow.leadingAnchor],
        [title.centerYAnchor constraintEqualToAnchor:titleRow.centerYAnchor],
        [identity.trailingAnchor constraintEqualToAnchor:titleRow.trailingAnchor],
        [identity.centerYAnchor constraintEqualToAnchor:titleRow.centerYAnchor],
        [identity.leadingAnchor constraintGreaterThanOrEqualToAnchor:title.trailingAnchor constant:10.0],
        [titleRow.heightAnchor constraintEqualToConstant:26.0],
    ]];

    _sourceLabel = [[UILabel alloc] initWithFrame:DLZero()];
    _sourceLabel.text = @"等待首帧数据…";
    _sourceLabel.font = DLMono(11.0, UIFontWeightMedium);
    _sourceLabel.textColor = DLRGB(kColorDim);
    _sourceLabel.numberOfLines = 2;

    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[ titleRow, _sourceLabel ]];
    header.axis = UILayoutConstraintAxisVertical;
    header.spacing = 3.0;
    [_root addArrangedSubview:header];
}

- (void)buildHardwareSection
{
    [self addSpacer:4.0];
    [_root addArrangedSubview:[self sectionTitle:@"01 · 温度 THERMAL · 1 Hz"]];
    [_root addArrangedSubview:[self grid:@[
        [self card:@"CPU" path:@"sensor.tsens.cpu"],
        [self card:@"GPU" path:@"sensor.tsens.gpu"],
        [self card:@"DDR" path:@"sensor.tsens.ddr"],
        [self card:@"WLAN" path:@"sensor.tsens.wlan"],
        [self card:@"壳温" path:@"sensor.adc.skin"],
        [self card:@"主板" path:@"sensor.adc.quiet"],
        [self card:@"PMIC" path:@"sensor.adc.pmic_die"],
        [self card:@"充电" path:@"sensor.adc.chg_temp"],
        [self card:@"Hub" path:@"sensor.temp.soc"],
    ] perRow:3]];
    [_root addArrangedSubview:[self footnote:
        @"数值按内核 unit 列换算：mC→°C ÷1000 · 0.1C→°C ÷10 · Pa→hPa ÷100 · nT→µT ÷1000"]];

    [self addSpacer:6.0];
    [_root addArrangedSubview:[self sectionTitle:@"02 · 霍尔 / 姿态 / 环境"]];
    [_root addArrangedSubview:[self grid:@[
        [self card:@"盖子" path:@"sensor.hall.lid"],
        [self card:@"W3" path:@"sensor.hall.wcover3"],
        [self card:@"W4" path:@"sensor.hall.wcover4"],
        [self card:@"方向" path:@"sensor.motion.orient"],
        [self card:@"环境光" path:@"sensor.als.lux"],
        [self card:@"磁力计" path:@"sensor.mag.vec"],
        [self card:@"气压" path:@"sensor.baro.pa"],
    ] perRow:3]];
    [_root addArrangedSubview:[self footnote:
        @"W3/W4 = sensor.hall.wcover3/4 原始电平 · 方向 = sensor.motion.orient (p/ll/lr/ud) · DETAIL 档节点被掩码关闭时显示 —"]];

    [self addSpacer:6.0];
    [_root addArrangedSubview:[self sectionTitle:@"03 · 电池 POWER"]];
    [_root addArrangedSubview:[self grid:@[
        [self card:@"电量" path:@"power.battery.soc"],
        [self card:@"电流" path:@"power.battery.current_ma"],
        [self card:@"电压" path:@"power.battery.voltage_mv"],
    ] perRow:3]];
}

- (void)buildMotionSection
{
    [self addSpacer:8.0];
    [_root addArrangedSubview:[self sectionTitle:@"04 · 原生 CoreMotion · 20 Hz"]];
    _accelCard = [[DLCard alloc] initWithCaption:@"Accel g" path:nil];
    _gyroCard = [[DLCard alloc] initWithCaption:@"Gyro rad/s" path:nil];
    _magCard = [[DLCard alloc] initWithCaption:@"Mag µT" path:nil];
    _altimeterCard = [[DLCard alloc] initWithCaption:@"Altimeter kPa" path:nil];
    [_root addArrangedSubview:[self grid:@[ _accelCard, _gyroCard, _magCard, _altimeterCard ]
                                  perRow:4]];

    _availabilityLabel = [[UILabel alloc] initWithFrame:DLZero()];
    _availabilityLabel.text = @"avail  accel=? gyro=? mag=? baro=?";
    _availabilityLabel.font = DLMono(10.0, UIFontWeightRegular);
    _availabilityLabel.textColor = DLRGB(kColorDim);
    _availabilityLabel.numberOfLines = 2;
    [_root addArrangedSubview:_availabilityLabel];
}

- (void)buildBrightnessSection
{
    [self addSpacer:8.0];
    [_root addArrangedSubview:[self sectionTitle:@"05 · 原生背光 UIScreen.brightness"]];

    UIView *panel = [[UIView alloc] initWithFrame:DLZero()];
    panel.backgroundColor = DLRGB(kColorCard);
    panel.layer.cornerRadius = 8.0;
    panel.layer.borderWidth = 1.0;
    panel.layer.borderColor = DLRGB(kColorEdge).CGColor;

    _brightnessLabel = [[UILabel alloc] initWithFrame:DLZero()];
    _brightnessLabel.text = @"—";
    _brightnessLabel.font = DLMono(19.0, UIFontWeightSemibold);
    _brightnessLabel.textColor = DLRGB(kColorText);

    _brightnessSlider = [[UISlider alloc] initWithFrame:DLZero()];
    _brightnessSlider.minimumValue = 0.0;
    _brightnessSlider.maximumValue = 1.0;
    _brightnessSlider.minimumTrackTintColor = DLRGB(kColorAccent);
    _brightnessSlider.maximumTrackTintColor = DLRGB(kColorEdge);
    [_brightnessSlider addTarget:self
                          action:@selector(brightnessSliderChanged:)
                forControlEvents:UIControlEventValueChanged];

    for (UIView *view in @[ _brightnessLabel, _brightnessSlider ]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [panel addSubview:view];
    }
    [NSLayoutConstraint activateConstraints:@[
        [_brightnessLabel.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:12.0],
        [_brightnessLabel.centerYAnchor constraintEqualToAnchor:panel.centerYAnchor],
        [_brightnessLabel.widthAnchor constraintEqualToConstant:74.0],
        [_brightnessSlider.leadingAnchor constraintEqualToAnchor:_brightnessLabel.trailingAnchor constant:12.0],
        [_brightnessSlider.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-12.0],
        [_brightnessSlider.centerYAnchor constraintEqualToAnchor:panel.centerYAnchor],
        [panel.heightAnchor constraintEqualToConstant:56.0],
    ]];
    [_root addArrangedSubview:panel];
    [_root addArrangedSubview:[self footnote:
        @"滑块直接写 UIScreen.brightness(0.0–1.0)；拖到 0 屏幕全黑是预期行为。"]];
}

- (void)addSpacer:(CGFloat)height
{
    UIView *spacer = [[UIView alloc] initWithFrame:DLZero()];
    [spacer.heightAnchor constraintEqualToConstant:height].active = YES;
    [_root addArrangedSubview:spacer];
}

- (UILabel *)sectionTitle:(NSString *)text
{
    UILabel *label = [[UILabel alloc] initWithFrame:DLZero()];
    label.text = text;
    label.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    label.textColor = DLRGB(kColorDim);
    return label;
}

- (UILabel *)footnote:(NSString *)text
{
    UILabel *label = [[UILabel alloc] initWithFrame:DLZero()];
    label.text = text;
    label.font = DLMono(9.5, UIFontWeightRegular);
    label.textColor = DLRGB(kColorDim);
    label.numberOfLines = 0;
    return label;
}

- (DLCard *)card:(NSString *)caption path:(NSString *)path
{
    DLCard *card = [[DLCard alloc] initWithCaption:caption path:path];
    if (path.length > 0) [_cards addObject:card];
    return card;
}

- (UIStackView *)grid:(NSArray<DLCard *> *)cards perRow:(NSUInteger)perRow
{
    UIStackView *grid = [[UIStackView alloc] initWithFrame:DLZero()];
    grid.axis = UILayoutConstraintAxisVertical;
    grid.spacing = 8.0;

    NSMutableArray<UIView *> *row = [NSMutableArray arrayWithCapacity:perRow];
    for (DLCard *card in cards) {
        [row addObject:card];
        if (row.count == perRow) {
            [grid addArrangedSubview:[self row:row]];
            row = [NSMutableArray arrayWithCapacity:perRow];
        }
    }
    if (row.count > 0) {
        while (row.count < perRow) {
            [row addObject:[[UIView alloc] initWithFrame:DLZero()]];
        }
        [grid addArrangedSubview:[self row:row]];
    }
    return grid;
}

- (UIStackView *)row:(NSArray<UIView *> *)views
{
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:views];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.distribution = UIStackViewDistributionFillEqually;
    row.alignment = UIStackViewAlignmentFill;
    row.spacing = 8.0;
    [row.heightAnchor constraintEqualToConstant:54.0].active = YES;
    return row;
}

/* -------------------------------------------------------------------- lifecycle --- */
- (void)viewDidLoad
{
    [super viewDidLoad];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self
               selector:@selector(probesDidEnterBackground:)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(probesWillEnterForeground:)
                   name:UIApplicationWillEnterForegroundNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(probesDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];
    [self startProbes];
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_hwTimer invalidate];
    [_motionTimer invalidate];
    [self stopMotion];
}

- (void)probesDidEnterBackground:(NSNotification *)note
{
    (void)note;
    [self stopProbes];      /* 退后台立刻停采集，别在后台烧电 */
}

- (void)probesWillEnterForeground:(NSNotification *)note
{
    (void)note;
    [self startProbes];
}

- (void)probesDidBecomeActive:(NSNotification *)note
{
    (void)note;
    [self syncBrightness];      /* 控制中心可能改过亮度 */
    [self updateAvailability];
}

- (void)startProbes
{
    if (_hwQueue == nil) {
        _hwQueue = dispatch_queue_create("org.unixnu.dagulab.hwmon", DISPATCH_QUEUE_SERIAL);
    }
    if (_session == nil) {
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.timeoutIntervalForRequest = 1.5;
        configuration.timeoutIntervalForResource = 3.0;
        configuration.waitsForConnectivity = NO;
        configuration.allowsCellularAccess = NO;
        _session = [NSURLSession sessionWithConfiguration:configuration];
    }
    if (_hwTimer == nil) {
        _hwTimer = [NSTimer timerWithTimeInterval:1.0
                                           target:self
                                         selector:@selector(hardwareTick)
                                         userInfo:nil
                                          repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_hwTimer forMode:NSRunLoopCommonModes];
    }
    if (_motionTimer == nil) {
        _motionTimer = [NSTimer timerWithTimeInterval:kMotionUIInterval
                                               target:self
                                             selector:@selector(motionTick)
                                             userInfo:nil
                                              repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_motionTimer forMode:NSRunLoopCommonModes];
    }
    [self startMotion];
    [self hardwareTick];        /* 不等第一秒 */
    [self updateAvailability];
    [self syncBrightness];
}

- (void)stopProbes
{
    [_hwTimer invalidate];
    _hwTimer = nil;
    [_motionTimer invalidate];
    _motionTimer = nil;
    [self stopMotion];
}

/* ------------------------------------------------------------------ hardware 1 Hz --- */
- (void)hardwareTick
{
    __weak DLProbeViewController *weakSelf = self;
    dispatch_queue_t queue = _hwQueue;
    dispatch_async(queue, ^{
        int error = 0;
        NSString *text = DLReadHwMonText(&error);
        NSDictionary<NSString *, NSDictionary *> *nodes = (text != nil) ? DLParseHwMonText(text) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            DLProbeViewController *self_ = weakSelf;
            if (self_ == nil) return;
            if (nodes != nil) {
                [self_ applyNodes:nodes source:DLSourceSysctl error:0];
            } else {
                [self_ sysctlFailedWith:error];
            }
        });
    });
}

- (void)applyNodes:(NSDictionary<NSString *, NSDictionary *> *)nodes
            source:(DLSource)source
             error:(int)error
{
    _source = source;
    _nodeCount = nodes.count;
    _lastErrno = (source == DLSourceHTTP) ? error : 0;

    for (DLCard *card in _cards) {
        NSDictionary *node = nodes[card.nodePath];
        [card showRaw:node[@"value"] unit:node[@"unit"]];
    }
    [self updateSourceLabel];
}

- (void)sysctlFailedWith:(int)error
{
    _lastErrno = error;
    if (!_httpHealthy) {
        _source = DLSourceError;
        _nodeCount = 0;
        [self updateSourceLabel];
    }
    [self fetchFallback];
}

- (void)updateSourceLabel
{
    NSString *text = @"等待首帧数据…";
    UIColor *color = DLRGB(kColorDim);

    switch (_source) {
        case DLSourceSysctl:
            text = [NSString stringWithFormat:@"sysctl 直读 · kern.hw_mon_read · %lu 节点",
                    (unsigned long)_nodeCount];
            color = DLRGB(kColorAccent);
            break;
        case DLSourceHTTP:
            text = [NSString stringWithFormat:@"HTTP :8766 回落 · errno=%d (%@) · %lu 节点",
                    _lastErrno, DLErrnoName(_lastErrno), (unsigned long)_nodeCount];
            color = DLRGB(kColorWarn);
            break;
        case DLSourceError:
            text = [NSString stringWithFormat:@"错误 errno=%d (%@) · HTTP :8766 无响应",
                    _lastErrno, DLErrnoName(_lastErrno)];
            color = DLRGB(kColorError);
            break;
        case DLSourceNone:
            break;
    }
    _sourceLabel.text = text;
    _sourceLabel.textColor = color;
}

/* ---------------------------------------------------------------- HTTP fallback --- */
- (void)fetchFallback
{
    if (_httpInFlight) return;
    _httpInFlight = YES;

    NSURL *url = [NSURL URLWithString:kFallbackURL];
    if (url == nil) {
        _httpInFlight = NO;
        return;
    }
    __weak DLProbeViewController *weakSelf = self;
    NSURLSessionDataTask *task = [_session dataTaskWithURL:url
                                         completionHandler:^(NSData *data, NSURLResponse *response,
                                                             NSError *error) {
        (void)response;
        DLProbeViewController *self_ = weakSelf;
        if (self_ == nil) return;
        NSDictionary<NSString *, NSDictionary *> *nodes =
            (data != nil && error == nil) ? DLParseNodesJSON(data) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            DLProbeViewController *strong = weakSelf;
            if (strong == nil) return;
            [strong finishFallbackWith:nodes];
        });
    }];
    [task resume];
}

- (void)finishFallbackWith:(NSDictionary<NSString *, NSDictionary *> *)nodes
{
    _httpInFlight = NO;
    if (nodes != nil) {
        _httpHealthy = YES;
        [self applyNodes:nodes source:DLSourceHTTP error:_lastErrno];
        return;
    }
    _httpHealthy = NO;
    _source = DLSourceError;
    _nodeCount = 0;
    [self updateSourceLabel];
}

/* ---------------------------------------------------------------- CoreMotion 20 Hz --- */
- (CMMotionManager *)motionManager
{
    if (_motion == nil) {
        _motion = [[CMMotionManager alloc] init];
        _motion.accelerometerUpdateInterval = kMotionInterval;
        _motion.gyroUpdateInterval = kMotionInterval;
        _motion.magnetometerUpdateInterval = kMotionInterval;
    }
    return _motion;
}

- (CMAltimeter *)altimeter
{
    if (_altimeter == nil) {
        _altimeter = [[CMAltimeter alloc] init];
    }
    return _altimeter;
}

- (void)startMotion
{
    CMMotionManager *motion = [self motionManager];
    if (_motionQueue == nil) {
        _motionQueue = [[NSOperationQueue alloc] init];
        _motionQueue.maxConcurrentOperationCount = 1;
        _motionQueue.qualityOfService = NSQualityOfServiceUserInitiated;
    }
    __weak DLProbeViewController *weakSelf = self;

    if ([motion isAccelerometerAvailable] && ![motion isAccelerometerActive]) {
        [motion startAccelerometerUpdatesToQueue:_motionQueue
                                     withHandler:^(CMAccelerometerData *data, NSError *error) {
            (void)error;
            DLProbeViewController *self_ = weakSelf;
            if (self_ == nil || data == nil) return;
            self_->_accel[0] = data.acceleration.x;
            self_->_accel[1] = data.acceleration.y;
            self_->_accel[2] = data.acceleration.z;
            self_->_haveAccel = YES;
        }];
    }
    if ([motion isGyroAvailable] && ![motion isGyroActive]) {
        [motion startGyroUpdatesToQueue:_motionQueue
                            withHandler:^(CMGyroData *data, NSError *error) {
            (void)error;
            DLProbeViewController *self_ = weakSelf;
            if (self_ == nil || data == nil) return;
            self_->_gyro[0] = data.rotationRate.x;
            self_->_gyro[1] = data.rotationRate.y;
            self_->_gyro[2] = data.rotationRate.z;
            self_->_haveGyro = YES;
        }];
    }
    if ([motion isMagnetometerAvailable] && ![motion isMagnetometerActive]) {
        [motion startMagnetometerUpdatesToQueue:_motionQueue
                                    withHandler:^(CMMagnetometerData *data, NSError *error) {
            (void)error;
            DLProbeViewController *self_ = weakSelf;
            if (self_ == nil || data == nil) return;
            self_->_mag[0] = data.magneticField.x;
            self_->_mag[1] = data.magneticField.y;
            self_->_mag[2] = data.magneticField.z;
            self_->_haveMag = YES;
        }];
    }
    CMAltimeter *altimeter = [self altimeter];
    if ([CMAltimeter isRelativeAltitudeAvailable] && !_altimeterRunning) {
        _altimeterRunning = YES;
        [altimeter startRelativeAltitudeUpdatesToQueue:_motionQueue
                                          withHandler:^(CMAltitudeData *data, NSError *error) {
            (void)error;
            DLProbeViewController *self_ = weakSelf;
            if (self_ == nil || data == nil) return;
            self_->_pressureKPa = data.pressure.doubleValue;
            self_->_relativeAltitudeM = data.relativeAltitude.doubleValue;
            self_->_haveAlt = YES;
        }];
    }
}

- (void)stopMotion
{
    [_motion stopAccelerometerUpdates];
    [_motion stopGyroUpdates];
    [_motion stopMagnetometerUpdates];
    if (_altimeterRunning) {
        [_altimeter stopRelativeAltitudeUpdates];
        _altimeterRunning = NO;
    }
}

- (void)motionTick
{
    [_accelCard showValue:!_haveAccel ? nil : [NSString stringWithFormat:@"%.3f, %.3f, %.3f",
                                               _accel[0], _accel[1], _accel[2]]];
    [_gyroCard showValue:!_haveGyro ? nil : [NSString stringWithFormat:@"%.3f, %.3f, %.3f",
                                             _gyro[0], _gyro[1], _gyro[2]]];
    [_magCard showValue:!_haveMag ? nil : [NSString stringWithFormat:@"%.1f, %.1f, %.1f",
                                           _mag[0], _mag[1], _mag[2]]];
    [_altimeterCard showValue:!_haveAlt ? nil : [NSString stringWithFormat:@"%.2f", _pressureKPa]];
    [_availabilityLabel setText:[NSString stringWithFormat:
        @"avail  accel=%s gyro=%s mag=%s baro=%s  ·  rel=%s%.2f m",
        [[self motionManager] isAccelerometerAvailable] ? "Y" : "N",
        [[self motionManager] isGyroAvailable] ? "Y" : "N",
        [[self motionManager] isMagnetometerAvailable] ? "Y" : "N",
        [CMAltimeter isRelativeAltitudeAvailable] ? "Y" : "N",
        (_relativeAltitudeM < 0.0) ? "" : "+", _relativeAltitudeM]];
}

- (void)updateAvailability
{
    [_availabilityLabel setText:[NSString stringWithFormat:
        @"avail  accel=%s gyro=%s mag=%s baro=%s  ·  20 Hz，退后台停止",
        [[self motionManager] isAccelerometerAvailable] ? "Y" : "N",
        [[self motionManager] isGyroAvailable] ? "Y" : "N",
        [[self motionManager] isMagnetometerAvailable] ? "Y" : "N",
        [CMAltimeter isRelativeAltitudeAvailable] ? "Y" : "N"]];
}

/* --------------------------------------------------------------------- backlight --- */
- (void)syncBrightness
{
    const CGFloat brightness = [UIScreen mainScreen].brightness;
    _brightnessSlider.value = (float)brightness;
    _brightnessLabel.text = [NSString stringWithFormat:@"%.0f%%", brightness * 100.0];
}

- (void)brightnessSliderChanged:(UISlider *)slider
{
    [UIScreen mainScreen].brightness = (CGFloat)slider.value;
    _brightnessLabel.text = [NSString stringWithFormat:@"%.0f%%", (double)slider.value * 100.0];
}

@end

/* --------------------------------------------------------------------- delegate --- */
@implementation DLProbeApp

- (BOOL)application:(UIApplication *)application
        didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
    (void)application;
    (void)launchOptions;

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.backgroundColor = DLRGB(kColorBackground);
    self.window.rootViewController = [[DLProbeViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end
