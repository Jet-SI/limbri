// Native inspector popover. Blood owns the style, undo history and recent paints.
#import "popover.h"

static NSString *hexRGB(NSString *input) {
    NSString *s=[input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if([s hasPrefix:@"#"])s=[s substringFromIndex:1];
    if(s.length!=6 || [s rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet].location!=NSNotFound)return nil;
    return s.uppercaseString;
}
static NSColor *rgbColor(NSString *hex) {
    unsigned value=0;
    [[NSScanner scannerWithString:hex] scanHexInt:&value];
    return [NSColor colorWithSRGBRed:(value>>16)/255. green:((value>>8)&255)/255. blue:(value&255)/255. alpha:1];
}
static NSString *rgbText(NSColor *color) {
    NSColor *c=[color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    return [NSString stringWithFormat:@"%02X%02X%02X",(unsigned)lround(c.redComponent*255),
        (unsigned)lround(c.greenComponent*255),(unsigned)lround(c.blueComponent*255)];
}
static NSArray<NSString *> *paintList(NSString *text,NSUInteger limit,BOOL alpha) {
    NSMutableArray *list=[NSMutableArray array];
    for(NSString *value in [text componentsSeparatedByString:@"|"]){
        if(list.count==limit)break;
        if(![value hasPrefix:@"#"] || (value.length!=7 && value.length!=9))continue;
        if(!hexRGB([value substringToIndex:7]))continue;
        if(value.length==9 && !hexRGB([value substringFromIndex:3]))continue;
        [list addObject:alpha ? value.uppercaseString : [value substringToIndex:7].uppercaseString];
    }
    return list;
}
static unsigned alphaByte(NSString *value) {
    unsigned a=255;
    if(value.length==9)[[NSScanner scannerWithString:[value substringFromIndex:7]] scanHexInt:&a];
    return a;
}

@interface PaintButton : NSButton
@property(copy) NSString *paint;
@property BOOL selectedPaint;
@property BOOL recent;
@property BOOL wheel;
@end
@implementation PaintButton
- (void)drawRect:(NSRect)dirtyRect {
    NSRect r=NSInsetRect(self.bounds,0.5,0.5);
    NSBezierPath *path=[NSBezierPath bezierPathWithRoundedRect:r xRadius:6 yRadius:6];
    [NSGraphicsContext saveGraphicsState];
    [path addClip];
    if(_wheel){
        // A small colour wheel opens the macOS colour panel, including its eyedropper.
        for(int i=0;i<72;i++){
            NSBezierPath *wedge=[NSBezierPath bezierPath];
            [wedge moveToPoint:NSMakePoint(12,12)];
            [wedge appendBezierPathWithArcWithCenter:NSMakePoint(12,12) radius:19 startAngle:i*5 endAngle:i*5+7];
            [[NSColor colorWithHue:i/72. saturation:0.94 brightness:1 alpha:1] setFill];
            [wedge fill];
        }
    }else if(_paint.length>=7){
        CGFloat alpha=alphaByte(_paint)/255.;
        if(alpha<1){
            [NSColor.whiteColor setFill];NSRectFill(r);
            [[NSColor colorWithWhite:0.8 alpha:1] setFill];
            for(int y=0;y<6;y++)for(int x=y%2;x<6;x+=2)NSRectFill(NSMakeRect(4*x,4*y,4,4));
        }
        [[rgbColor([_paint substringWithRange:NSMakeRange(1,6)]) colorWithAlphaComponent:alpha] setFill];
        [path fill];
    }
    if(self.highlighted){[[NSColor colorWithWhite:0 alpha:0.16] setFill];[path fill];}
    [NSGraphicsContext restoreGraphicsState];
    [[NSColor.labelColor colorWithAlphaComponent:0.13] setStroke];[path stroke];
    if(_selectedPaint){
        [NSColor.blackColor setStroke];[path stroke];
        [NSColor.whiteColor setStroke];
        NSBezierPath *ring=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,2.5,2.5) xRadius:4 yRadius:4];
        ring.lineWidth=2;[ring stroke];
    }
}
@end

@interface PaintView : NSView
@end
@implementation PaintView
- (BOOL)isFlipped {return YES;}
@end

@interface PaintPicker : LimbriPopover <NSTextFieldDelegate>
@property(strong) NSTextField *hexField,*percent,*tagName;
@property(strong) PaintButton *preview;
@property(strong) NSColorWell *well;
@property(strong) NSMutableArray<PaintButton *> *chips;
@property BOOL english;
@property BOOL openedPanel;
@property BOOL panelWasVisible;
@property unsigned alpha;
@end

@implementation PaintPicker
- (NSString *)text:(NSString *)zh en:(NSString *)en {return _english ? en : zh;}
- (NSTextField *)field:(NSRect)r label:(NSString *)label {
    NSTextField *box=[[NSTextField alloc] initWithFrame:r];
    box.delegate=self;
    box.usesSingleLineMode=YES;
    box.cell.scrollable=YES;
    box.font=[NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
    box.placeholderString=label;
    [box setAccessibilityLabel:label];
    [self.view addSubview:box];
    return box;
}
- (void)heading:(NSString *)text y:(CGFloat)y {
    NSTextField *label=[NSTextField labelWithString:text];
    label.frame=NSMakeRect(16,y,144,20);
    label.font=[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    [self.view addSubview:label];
}
- (PaintButton *)button:(CGFloat)x y:(CGFloat)y action:(SEL)action label:(NSString *)label {
    PaintButton *button=[[PaintButton alloc] initWithFrame:NSMakeRect(x,y,24,24)];
    button.bordered=NO;button.title=@"";
    button.target=self;button.action=action;
    button.toolTip=label;
    [button setAccessibilityLabel:label];
    [self.view addSubview:button];
    return button;
}
- (void)row:(NSArray<NSString *> *)values y:(CGFloat)y recent:(BOOL)recent {
    for(NSUInteger i=0;i<values.count;i++){
        NSString *value=values[i];
        PaintButton *button=[self button:16+26*(i%9) y:y+26*(i/9) action:@selector(pick:) label:value];
        button.paint=value;button.recent=recent;
        [_chips addObject:button];
    }
}
- (instancetype)initWithPaint:(NSString *)paint palette:(NSString *)palette recent:(NSString *)recent
                      addTag:(BOOL)addTag alpha:(BOOL)alpha english:(BOOL)english {
    if(!(self=[super initWithNibName:nil bundle:nil]))return nil;
    _english=english;
    _chips=[NSMutableArray array];
    _well=[[NSColorWell alloc] initWithFrame:NSZeroRect];
    _well.target=self;_well.action=@selector(wellChanged:);
    self.view=[[PaintView alloc] initWithFrame:NSMakeRect(0,0,264,400)];
    CGFloat y=16;
    if(addTag){
        _tagName=[self field:NSMakeRect(16,y,232,26) label:[self text:@"标签名称" en:@"Tag name"]];
        _tagName.font=[NSFont systemFontOfSize:13];
        y+=40;
    }
    [self row:@[@"#FFFFFF",@"#ECEDEF",@"#D0D1D4",@"#ADB0B4",@"#888B90",@"#616367",@"#34363A",@"#18191B",@"#000000",
                @"#FFE16B",@"#FF999F",@"#8CDCA3",@"#65DCCE",@"#89DAF8",@"#68B8FA",@"#8795D6",@"#C589D3",@"#FFA9D4",
                @"#FFC519",@"#FF5B60",@"#38CF65",@"#00B6A5",@"#2EBBD9",@"#0A93ED",@"#4D5CB6",@"#A538BA",@"#E77FB6",
                @"#FF9D00",@"#FA4708",@"#14A532",@"#00877C",@"#008EAF",@"#0069CF",@"#323D99",@"#78249D",@"#C73781",
                @"#F56B00",@"#D83135",@"#177E27",@"#075C59",@"#045469",@"#004E91",@"#1E2871",@"#512078",@"#963B69"] y:y recent:NO];
    y+=136;
    _hexField=[self field:NSMakeRect(16,y,alpha?100:164,24) label:@"#RRGGBB"];
    if(alpha){
        _percent=[self field:NSMakeRect(120,y,60,24) label:[self text:@"不透明度" en:@"Opacity"]];
        _percent.alignment=NSTextAlignmentCenter;
    }
    _preview=[self button:188 y:y action:@selector(apply:) label:[self text:@"应用颜色  ↩" en:@"Apply Color  ↩"]];
    PaintButton *wheel=[self button:224 y:y action:@selector(showPanel:) label:[self text:@"系统取色器" en:@"System Colors"]];
    wheel.wheel=YES;
    y+=44;
    [self heading:[self text:@"当前风格" en:@"Current Style"] y:y];
    if(!addTag){
        NSButton *reset=[NSButton buttonWithTitle:[self text:@"恢复默认" en:@"Reset"] target:self action:@selector(reset:)];
        reset.bordered=NO;reset.font=[NSFont systemFontOfSize:12];reset.contentTintColor=NSColor.secondaryLabelColor;
        reset.frame=NSMakeRect(172,y-4,80,24);[self.view addSubview:reset];
    }
    [self row:paintList(palette,6,NO) y:y+24 recent:NO];
    y+=48;
    NSArray *history=paintList(recent,9,alpha);
    if(history.count){
        [self heading:[self text:@"最近使用" en:@"Recent"] y:y+16];
        [self row:history y:y+40 recent:YES];
        y+=64;
    }
    [self.view setFrameSize:NSMakeSize(264,y+16)];
    self.preferredContentSize=self.view.frame.size;
    [self setPaint:paintList(paint,1,alpha).firstObject ?: @"#000000"];
    return self;
}
- (void)setPaint:(NSString *)paint {
    _alpha=_percent ? alphaByte(paint) : 255;
    _hexField.stringValue=[paint substringToIndex:7];
    _percent.stringValue=[NSString stringWithFormat:@"%ld%%",lround(_alpha*100./255.)];
    [self refresh];
}
- (void)refresh {
    NSString *hex=hexRGB(_hexField.stringValue);
    NSString *value=nil;
    if(hex && _alpha<=255){
        value=_alpha==255 ? [@"#" stringByAppendingString:hex] :
            [NSString stringWithFormat:@"#%@%02X",hex,_alpha];
        NSColor *rgb=rgbColor(hex);
        if(![rgbText(_well.color) isEqual:hex])_well.color=rgb;
    }
    _hexField.textColor=hex ? NSColor.labelColor : NSColor.systemRedColor;
    _percent.textColor=_alpha<=255 ? NSColor.labelColor : NSColor.systemRedColor;
    _preview.paint=value;_preview.enabled=value!=nil;_preview.needsDisplay=YES;
    for(PaintButton *button in _chips){
        button.selectedPaint=[value isEqual:button.paint];
        button.needsDisplay=YES;
    }
}
- (void)controlTextDidChange:(NSNotification *)n {
    if(n.object==_percent && _percent){
        NSString *s=[_percent.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if([s hasSuffix:@"%"])s=[s substringToIndex:s.length-1];
        BOOL digits=s.length && s.length<=3 &&
            [s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location==NSNotFound;
        _alpha=digits && s.integerValue<=100 ? (unsigned)lround(s.integerValue*255./100) : 256;
    }
    if(n.object!=_tagName)[self refresh];
}
- (void)apply:(id)sender {
    if(!_preview.paint){NSBeep();return;}
    if(!_tagName){_choice=_preview.paint;return;}
    NSString *name=[_tagName.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    while([name hasPrefix:@"#"])name=[[name substringFromIndex:1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if(!name.length || [name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@",，、\n\r"]].location!=NSNotFound){
        [_tagName selectText:nil];NSBeep();return;
    }
    _choice=[NSString stringWithFormat:@"%@\n%@",_preview.paint,name];
}
- (void)pick:(PaintButton *)button {
    // Preset and theme chips change the hue without discarding typed opacity.
    if(button.recent)[self setPaint:button.paint];
    else if(_alpha>255){[_percent selectText:nil];NSBeep();return;}
    else {_hexField.stringValue=button.paint;[self refresh];}
    [self apply:nil];
}
- (void)reset:(id)sender {_choice=@"Auto";}
- (NSWindow *)auxiliaryWindow {return _openedPanel ? NSColorPanel.sharedColorPanel : nil;}
- (void)showPanel:(id)sender {
    NSColorPanel *panel=NSColorPanel.sharedColorPanel;
    if(!_openedPanel)_panelWasVisible=panel.visible;
    _openedPanel=YES;
    [_well activate:YES];[panel orderFront:nil];
}
- (void)wellChanged:(id)sender {
    _hexField.stringValue=[@"#" stringByAppendingString:rgbText(_well.color)];
    [self refresh];
}
- (BOOL)control:(NSControl *)control textView:(NSTextView *)editor doCommandBySelector:(SEL)command {
    if(editor.hasMarkedText)return NO;
    if(command==@selector(insertNewline:)){[self apply:nil];return YES;}
    if(command==@selector(cancelOperation:)){_choice=@"";return YES;}
    return NO;
}
@end

NSString *LimbriPickColor(NSView *surface,NSRect rect,NSString *initial,NSString *palette,
                         NSString *recent,BOOL tag,BOOL alpha,BOOL english) {
    PaintPicker *picker=[[PaintPicker alloc] initWithPaint:initial palette:palette recent:recent
        addTag:tag alpha:alpha english:english];
    NSString *choice=[picker showFrom:surface rect:rect focus:picker.tagName ?: picker.hexField];
    if(picker.openedPanel){
        [picker.well deactivate];
        if(!picker.panelWasVisible)[NSColorPanel.sharedColorPanel orderOut:nil];
    }
    return choice;
}

// Exercise the same controls without showing a window or changing system colours.
bool LimbriColorTest(void) {
    NSString *palette=@"#123456|#00ABCD|#CC8844|#CC44AA|#BBCC33|#EEEEEE";
    PaintPicker *p=[[PaintPicker alloc] initWithPaint:@"#0088ff80" palette:palette
        recent:@"#334455|broken|#00cc0080" addTag:NO alpha:YES english:YES];
    if(p.chips.count!=53 || ![p.preview.paint isEqual:@"#0088FF80"] || ![p.percent.stringValue isEqual:@"50%"])return false;
    p.hexField.stringValue=@"#1122zz";[p refresh];
    if(p.preview.enabled || p.choice)return false;
    p.hexField.stringValue=@" 01aB0f ";[p refresh];
    if(!p.preview.enabled || ![rgbText(p.well.color) isEqual:@"01AB0F"])return false;
    NSNotification *edit=[NSNotification notificationWithName:NSControlTextDidChangeNotification object:p.percent];
    p.percent.stringValue=@"101";[p controlTextDidChange:edit];
    if(p.preview.enabled)return false;
    p.percent.stringValue=@"0%";[p controlTextDidChange:edit];
    if(![p.preview.paint isEqual:@"#01AB0F00"])return false;
    p.percent.stringValue=@"100";[p controlTextDidChange:edit];
    p.well.color=NSColor.redColor;[p wellChanged:nil];
    if(![p.hexField.stringValue isEqual:@"#FF0000"])return false;
    [p pick:p.chips[45]];
    if(![p.choice isEqual:@"#123456"] || !p.chips[45].selectedPaint)return false;
    [p pick:p.chips.lastObject];
    if(![p.choice isEqual:@"#00CC0080"])return false;
    [p pick:p.chips.firstObject];
    if(![p.choice isEqual:@"#FFFFFF80"])return false;
    [p pick:p.chips[51]];
    if(![p.choice isEqual:@"#334455"] || p.alpha!=255)return false;
    [p reset:nil];
    if(![p.choice isEqual:@"Auto"])return false;
    PaintPicker *tag=[[PaintPicker alloc] initWithPaint:@"#123456" palette:palette
        recent:@"" addTag:YES alpha:YES english:NO];
    tag.tagName.stringValue=@" #重点 ";
    [tag pick:tag.chips.firstObject];
    return [tag.choice isEqual:@"#FFFFFF\n重点"];
}
