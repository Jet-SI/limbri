// AppKit adapter. The application owns the state, hit testing and display list.
// Calls run on the main thread. Never hold a pointer into a Blood buffer.
#import <AppKit/AppKit.h>
#import <unistd.h>
#import <sys/stat.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Security/Security.h>
#import <ImageIO/ImageIO.h>
#import <CoreText/CoreText.h>

#define SLICE(name) const uint8_t *name, size_t name##Len
#define TXT(name) ([[NSString alloc] initWithBytes:name length:name##Len encoding:NSUTF8StringEncoding] ?: @"")
typedef struct { double x,y,dx,dy,w,h; uint64_t kind,key,mods,count,dark; } Input;
static NSMutableArray<NSValue *> *queue;
static NSMutableArray<void (^)(void)> *frame, *nextFrame;
static NSWindow *window;
static NSPanel *settings;
static NSArray *previous;
static NSTextField *field;
static NSTextField *tagField, *findField;
static NSData *result;
static NSCache *images;
static uint64_t stringResult(NSString *s) {
    result = [s dataUsingEncoding:NSUTF8StringEncoding];
    return result.length;
}
void lb_copy(uint8_t *dest, size_t n) {
    if (n == result.length && n) memcpy(dest, result.bytes, n);
    result = nil;
}
static void post(Input i) {
    [queue addObject:[NSValue valueWithBytes:&i objCType:@encode(Input)]];
}
static void action(uint64_t key, uint64_t mods) { post((Input){.kind=6,.key=key,.mods=mods}); }
static uint64_t modifiers(NSEventModifierFlags f) {
    return !!(f & NSEventModifierFlagCommand) + 2*!!(f & NSEventModifierFlagShift) + 4*!!(f & NSEventModifierFlagOption);
}
static NSString *editValue;
static NSMutableArray<NSString *> *documents;
uint64_t lb_document(void){
    if(!documents.count)return 0;
    NSString *name=documents.firstObject;
    [documents removeObjectAtIndex:0];
    return stringResult(name);
}
static NSEvent *typing;
static void finishEdit(BOOL commit) {
    if (!field) return;
    NSTextField *f=field; field=nil;
    editValue = [f.currentEditor.string copy] ?: f.stringValue;
    [f removeFromSuperview];
    [window makeFirstResponder:window.initialFirstResponder];
    post((Input){.kind=commit ? 7 : 8});
}
// A short title bar would put the buttons outside their native hit area.
// Reserve a unified title bar and keep AppKit's own controls and spacing.
static CGFloat editorAxis;
static const NSWindowButton windowButtons[]={NSWindowCloseButton,NSWindowMiniaturizeButton,NSWindowZoomButton};
static void alignButtons(void) {
    if(!editorAxis || (window.styleMask & NSWindowStyleMaskFullScreen))return;
    for(int i=0;i<3;i++){
        NSButton *button=[window standardWindowButton:windowButtons[i]];
        NSView *bar=button.superview;
        if(!bar)continue;
        NSPoint top=[bar convertPoint:NSMakePoint(0,NSMaxY(window.contentView.bounds)-editorAxis)
                            fromView:window.contentView];
        NSRect frame=button.frame;
        CGFloat y=MAX(NSMinY(bar.bounds),MIN(NSMaxY(bar.bounds)-NSHeight(frame),round(top.y-NSHeight(frame)/2)));
        if(y!=NSMinY(frame))[button setFrameOrigin:NSMakePoint(NSMinX(frame),y)];
    }
}
void lb_titlebar(double center) {
    if(!window || center==editorAxis)return;
    editorAxis=center;
    window.toolbar=center ? [[NSToolbar alloc] initWithIdentifier:@"LimbriEditor"] : nil;
    [window layoutIfNeeded];
    alignButtons();
}
@interface Surface : NSView <NSWindowDelegate, NSApplicationDelegate, NSTextFieldDelegate>
@property NSInteger tagValue;
@end
@implementation Surface
- (void)pickItem:(NSMenuItem *)item {self.tagValue=item.tag;}
- (BOOL)application:(NSApplication *)app openFile:(NSString *)filename {
    finishEdit(YES);
    if(!documents)documents=[NSMutableArray array];
    [documents addObject:filename];post((Input){.kind=15});return YES;
}
- (BOOL)isFlipped {return YES;}
- (BOOL)acceptsFirstResponder {return YES;}
- (void)drawRect:(NSRect)r { for (void (^paint)(void) in (settings && self.window==window?previous:frame)) paint(); }
- (void)viewDidChangeEffectiveAppearance { post((Input){.kind=1}); }
- (void)windowDidResize:(NSNotification *)n { alignButtons();post((Input){.kind=1}); }
- (void)windowDidExitFullScreen:(NSNotification *)n { alignButtons(); }
- (void)windowDidBecomeKey:(NSNotification *)n { alignButtons(); }
- (void)windowDidResignKey:(NSNotification *)n { if(n.object==window)post((Input){.kind=17}); }
- (BOOL)windowShouldClose:(NSWindow *)sender { if(sender==settings){post((Input){.kind=16});return NO;} finishEdit(YES); post((Input){.kind=9}); return NO; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    [self windowShouldClose:window]; return NSTerminateCancel;
}
- (void)mouse:(NSEvent *)e kind:(uint64_t)kind {
    NSPoint p=[self convertPoint:e.locationInWindow fromView:nil];
    if(settings && self.window!=settings)return;
    Input i={.kind=kind,.x=p.x,.y=p.y,.mods=modifiers(e.modifierFlags)};
    if (kind==2) { i.count=e.clickCount; finishEdit(YES); }
    if (kind==5) {
        double factor=e.hasPreciseScrollingDeltas?1:16;
        i.dx=e.scrollingDeltaX*factor; i.dy=e.scrollingDeltaY*factor;
    }
    post(i);
}
- (void)mouseDown:(NSEvent *)e { [self mouse:e kind:2]; }
- (void)mouseDragged:(NSEvent *)e { [self mouse:e kind:3]; }
- (void)mouseUp:(NSEvent *)e { [self mouse:e kind:4]; }
- (void)scrollWheel:(NSEvent *)e { [self mouse:e kind:5]; }
- (void)rightMouseDown:(NSEvent *)e { finishEdit(YES); [self mouse:e kind:10]; }
- (void)mouseMoved:(NSEvent *)e { [self mouse:e kind:11]; }
- (void)mouseExited:(NSEvent *)event {post((Input){.kind=21});}
- (void)keyDown:(NSEvent *)e {
    if(!(modifiers(e.modifierFlags)&5) && e.characters.length &&
        [e.characters characterAtIndex:0]>=32 && [e.characters characterAtIndex:0]!=127 &&
        [e.characters characterAtIndex:0]<0xf700){
        typing=e; post((Input){.kind=14});return;
    }
    action(e.keyCode,modifiers(e.modifierFlags));
}
- (void)menuAction:(NSMenuItem *)item { finishEdit(YES); action(item.tag%256,item.tag/256); }
- (BOOL)control:(NSControl *)c textView:(NSTextView *)v doCommandBySelector:(SEL)s {
    if (v.hasMarkedText) return NO;
    if (c==findField) {
        if(s==@selector(insertNewline:)) {action(36,modifiers(NSApp.currentEvent.modifierFlags));return YES;}
        if(s==@selector(cancelOperation:)) {action(53,0);return YES;}
        return NO;
    }
    if (c==tagField) {
        if(s==@selector(insertNewline:)) {post((Input){.kind=18});return YES;}
        if(s==@selector(cancelOperation:)) {action(53,0);return YES;}
        return NO;
    }
    if (s==@selector(cancelOperation:)) {finishEdit(NO); return YES;}
    if (s==@selector(insertNewline:) || s==@selector(insertTab:)) {
        finishEdit(YES);
        if(queue.count) {
            Input ev={.kind=7,.key=s==@selector(insertTab:)?48:36};
            queue[queue.count-1]=[NSValue valueWithBytes:&ev objCType:@encode(Input)];
        }
        return YES;
    }
    return NO;
}
- (void)controlTextDidChange:(NSNotification *)n {
    if(n.object==findField && ![(NSTextView *)findField.currentEditor hasMarkedText])post((Input){.kind=19});
}
- (void)controlTextDidEndEditing:(NSNotification *)n {if (n.object==field) finishEdit(YES);}
@end
static Surface *surface;
static NSMenu *menus[8];
static bool english;
static NSString *localized(NSString *zh, NSString *en) {return english ? en : zh;}
bool lb_english(void) {return english;}
void lb_language(SLICE(preference)) {
    @autoreleasepool {
        NSString *choice=TXT(preference);
        if(![choice isEqual:@"zh-Hans"] && ![choice isEqual:@"en"])
            choice=NSLocale.preferredLanguages.firstObject ?: @"en";
        english=![[choice componentsSeparatedByString:@"-"].firstObject.lowercaseString isEqual:@"zh"];
        window.title=localized(@"Limbri · 枝间",@"Limbri");
        settings.title=localized(@"设置",@"Settings");
        findField.placeholderString=localized(@"查找主题",@"Find topics");
        tagField.placeholderString=localized(@"添加标签，逗号分隔",@"Tags, separated by commas");
    }
}

void lb_menu(uint64_t index, SLICE(t), SLICE(shortcut), uint64_t key, uint64_t mods) {
    if(index>=8) return;
    // Rebuild from the first top-level title, keeping the same shortcuts.
    if(index==0 && key==0 && mods==0 && menus[0]) {
        for(size_t i=0;i<8;i++)menus[i]=nil;
        NSApp.mainMenu=[NSMenu new];
    }
    if(!menus[index]) {
        NSMenuItem *m=[NSApp.mainMenu addItemWithTitle:TXT(t) action:nil keyEquivalent:@""];
        m.submenu=menus[index]=[[NSMenu alloc]initWithTitle:TXT(t)];
        return;
    }
    NSMenuItem *mi=[menus[index] addItemWithTitle:TXT(t) action:@selector(menuAction:) keyEquivalent:TXT(shortcut)];
    mi.keyEquivalentModifierMask=(mods&1?NSEventModifierFlagCommand:0)|(mods&2?NSEventModifierFlagShift:0)|(mods&4?NSEventModifierFlagOption:0);
    mi.tag=mods*256+key; mi.target=surface;
}
static NSString *assetRoot;
static NSString *assetFolder(NSString *fallback){
    NSString *packaged=[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"assets"];
    if([NSBundle.mainBundle.bundleIdentifier isEqual:@"app.limbri.blood"])return packaged;
    NSString *next=[[[NSBundle.mainBundle.executablePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"assets"];
    if([NSFileManager.defaultManager fileExistsAtPath:next])return next;
    return fallback;
}
void lb_start(SLICE(folder)) {
    @autoreleasepool {
        assetRoot=assetFolder(TXT(folder));
        queue=[NSMutableArray array]; images=[NSCache new]; images.countLimit=100;
        [NSApplication sharedApplication];
        // The command-line build has no Info.plist to supply the Dock icon.
        if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleIconFile"]) {
            NSString *artwork=[assetRoot stringByAppendingPathComponent:@"brand/AppIcon.svg"];
            NSImage *icon=[[NSImage alloc] initWithContentsOfFile:artwork];
            if (icon) NSApp.applicationIconImage=icon;
        }
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        // Smoke tests click the expanded toolbar. A small virtual display can
        // otherwise move those controls into the Insert menu.
        BOOL smoke=[NSProcessInfo.processInfo.arguments containsObject:@"--smoke"];
        NSRect rect=NSMakeRect(0,0,1024,640);
        if(!smoke) {
            NSSize screen=NSScreen.mainScreen.visibleFrame.size;
            rect.size.width=MIN(screen.width-36,rect.size.width);
            rect.size.height=MIN(screen.height-72,rect.size.height);
        }
        window=[[NSWindow alloc] initWithContentRect:rect styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable|NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
        window.title=localized(@"Limbri · 枝间",@"Limbri"); window.titleVisibility=NSWindowTitleHidden; window.titlebarAppearsTransparent=YES;
        window.toolbarStyle=NSWindowToolbarStyleUnified;
        window.titlebarSeparatorStyle=NSTitlebarSeparatorStyleNone;
        window.minSize=NSMakeSize(840,500); window.acceptsMouseMovedEvents=YES;
        window.opaque=NO;
        window.backgroundColor=NSColor.clearColor;
        NSVisualEffectView *material=[[NSVisualEffectView alloc]initWithFrame:rect];
        material.material=NSVisualEffectMaterialSidebar;
        material.blendingMode=NSVisualEffectBlendingModeBehindWindow;
        material.state=NSVisualEffectStateFollowsWindowActiveState;
        window.contentView=material;
        surface=[[Surface alloc]initWithFrame:material.bounds];
        surface.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;
        surface.wantsLayer=YES;
        [surface addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingActiveInKeyWindow|NSTrackingInVisibleRect|NSTrackingMouseEnteredAndExited
            owner:surface userInfo:nil]];
        [material addSubview:surface];
        window.initialFirstResponder=surface;
        window.delegate=surface; NSApp.delegate=surface; [window makeFirstResponder:surface];
        NSApp.mainMenu=[NSMenu new];
        [NSApp finishLaunching];
        if(smoke){ post((Input){.kind=1}); return; }
        [window center]; [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES]; post((Input){.kind=1});
    }
}
// A deadline is armed only during a transition or a pending hover. Input
// takes priority over the next frame. Idle windows sleep in AppKit.
static NSDate *wakeDate;
void lb_wake(uint64_t ms){wakeDate=ms?[NSDate dateWithTimeIntervalSinceNow:ms/1000.]:nil;}
bool lb_reduced(void){return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;}
void lb_poll(Input *out) {
    @autoreleasepool {
        while(!queue.count) {
            @autoreleasepool {
                NSEvent *e=[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:(wakeDate ?: NSDate.distantFuture) inMode:NSDefaultRunLoopMode dequeue:YES];
                if(!e) {
                    if(wakeDate){wakeDate=nil;post((Input){.kind=20});}
                    continue;
                }
                if(e.type==NSEventTypeKeyDown && (e.modifierFlags & NSEventModifierFlagCommand)) {
                    if(!field && !tagField && !findField.currentEditor && (window.isKeyWindow||settings.isKeyWindow)) { [surface keyDown:e]; continue; }
                    if(field || tagField || findField.currentEditor) {
                        NSDictionary *sel=@{@"a":@"selectAll:",@"c":@"copy:",@"x":@"cut:",@"v":@"paste:",@"z":(modifiers(e.modifierFlags)&2?@"redo:":@"undo:")};
                        NSString *name=sel[e.charactersIgnoringModifiers.lowercaseString];
                        if(name) { [NSApp sendAction:NSSelectorFromString(name) to:nil from:nil]; continue; }
                        if(tagField)continue;
                        if(findField.currentEditor && e.keyCode==3){[findField.currentEditor selectAll:nil];continue;}
                        if(findField.currentEditor){[surface keyDown:e];continue;}
                    }
                }
                [NSApp sendEvent:e]; [NSApp updateWindows];
            }
        }
        [queue.firstObject getValue:out size:sizeof(Input)]; [queue removeObjectAtIndex:0];
        out->w=surface.bounds.size.width; out->h=surface.bounds.size.height;
        out->dark=[[window.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua,NSAppearanceNameAqua]] isEqual:NSAppearanceNameDarkAqua];
    }
}
static void *pool;
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);
void lb_begin(void) { pool=objc_autoreleasePoolPush(); nextFrame=[NSMutableArray array]; }
// Refresh the main window underneath the open settings panel.
void lb_end_background(void) {
    previous=nextFrame; nextFrame=nil;
    surface.needsDisplay=YES;
    objc_autoreleasePoolPop(pool); pool=NULL;
}
void lb_end(void) {
    frame=nextFrame; nextFrame=nil;
    NSView *view=settings ? settings.contentView : surface;
    view.needsDisplay=YES;
    [view.window displayIfNeeded];
    objc_autoreleasePoolPop(pool); pool=NULL;
}
static NSColor *ink(uint32_t c) {
    return [NSColor colorWithSRGBRed:((c>>16)&255)/255. green:((c>>8)&255)/255. blue:(c&255)/255. alpha:(c>>24)?(c>>24)/255.:1];
}
void lb_fade_group(bool start,double alpha) {
    [nextFrame addObject:^{
        CGContextRef ctx=NSGraphicsContext.currentContext.CGContext;
        if(start){
            CGContextSaveGState(ctx);
            CGContextSetAlpha(ctx,alpha);
        }else CGContextRestoreGState(ctx);
    }];
}
// Keep only the last open pane's draw commands, never its hit regions.
// Replaying those commands during close cannot capture a click.
void lb_pane(uint64_t side,uint64_t phase,double alpha) {
    static NSArray *contents[2];
    static NSUInteger first[2];
    if(side>1)return;
    switch(phase){
        case 1:
            if(alpha<1)lb_fade_group(true,alpha);
            first[side]=nextFrame.count;
            break;
        case 2:
            contents[side]=[nextFrame subarrayWithRange:NSMakeRange(first[side],nextFrame.count-first[side])];
            if(alpha<1)lb_fade_group(false,alpha);
            break;
        case 3:
            if(!contents[side])return;
            [nextFrame addObjectsFromArray:contents[side]];
            break;
        default: contents[side]=nil;break;
    }
}
// One system material behind the editor. Use an opaque base in snapshots and
// when Reduce Transparency is on. Copying also clears the previous frame.
void lb_backdrop(double w,double h,uint32_t c) {
    [nextFrame addObject:^{
        BOOL translucent=NSGraphicsContext.currentContext.drawingToScreen &&
            !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency;
        NSColor *base=ink(c);
        [[base colorWithAlphaComponent:translucent ? 0.48 : 1] setFill];
        NSRectFillUsingOperation(NSMakeRect(0,0,w,h), NSCompositingOperationCopy);
    }];
}

// A small resizable image keeps the corners and shadow at their original size.
// Never blur a full canvas or the map underneath the toolbars while panning.
void lb_plate(double x,double y,double w,double h,double radius,uint32_t c,double blur,double opacity) {
    CGFloat pad=ceil(blur*1.5)+2, cap=pad+radius;
    NSString *key=[NSString stringWithFormat:@"plate:%x:%g:%g:%g",c,radius,blur,opacity];
    NSImage *tile=[images objectForKey:key];
    if(!tile) {
        NSSize size=NSMakeSize(cap*2+4,cap*2+4);
        tile=[NSImage imageWithSize:size flipped:YES drawingHandler:^BOOL(NSRect bounds) {
            [NSGraphicsContext saveGraphicsState];
            NSShadow *shadow=[NSShadow new];
            shadow.shadowColor=[NSColor colorWithWhite:0 alpha:opacity];
            shadow.shadowBlurRadius=blur;
            shadow.shadowOffset=NSMakeSize(0,-2);
            [shadow set];
            [ink(c) setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds,pad,pad)
                xRadius:radius yRadius:radius] fill];
            [NSGraphicsContext restoreGraphicsState];
            return YES;
        }];
        tile.capInsets=NSEdgeInsetsMake(cap,cap,cap,cap);
        tile.resizingMode=NSImageResizingModeStretch;
        [images setObject:tile forKey:key];
    }
    [nextFrame addObject:^{
        NSRect bounds=NSMakeRect(x,y,w,h);
        NSRect dst=NSInsetRect(bounds,-pad,-pad);
        // The canvas has a flat opaque centre. Only sample the resizable
        // shadow at its edges, even when the window is very large.
        BOOL flat=w>240 && h>240 && !(c>>24);
        if(flat){
            NSRect centre=NSIntegralRectWithOptions(NSInsetRect(bounds,radius,radius),NSAlignAllEdgesInward);
            [ink(c) setFill];NSRectFill(centre);
            [NSGraphicsContext saveGraphicsState];
            NSBezierPath *edge=[NSBezierPath bezierPathWithRect:dst];
            [edge appendBezierPathWithRect:centre];
            edge.windingRule=NSWindingRuleEvenOdd;
            [edge addClip];
        }
        [tile drawInRect:dst
                fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                fraction:1 respectFlipped:YES hints:nil];
        if(flat)[NSGraphicsContext restoreGraphicsState];
    }];
}

void lb_round_clip(double x,double y,double w,double h,double radius) {
    [nextFrame addObject:^{
        [NSGraphicsContext saveGraphicsState];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x,y,w,h)
            xRadius:radius yRadius:radius] addClip];
    }];
}
// A vector target for the same frame primitives used on screen and for print.
static NSMutableString *svg;
void lb_svg(double w,double h){
    svg=[NSMutableString stringWithFormat:@"<svg xmlns='http://www.w3.org/2000/svg' width='%g' height='%g' viewBox='0 0 %g %g'>",w,h,w,h];
}
static NSString *xmlText(NSString *text) {
    NSString *clean=[[text componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@" "];
    return [[[clean stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"] stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"] stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
}
void lb_box(double x,double y,double w,double h,double r,uint32_t c,double stroke) {
    if(svg){
        [svg appendFormat:@"<rect x='%g' y='%g' width='%g' height='%g' rx='%g' %@='#%06x' stroke-width='%g'/>",x,y,w,h,r,stroke?@"fill='none' stroke":@"fill",c&0xffffff,stroke];return;
    }
    [nextFrame addObject:^{
        NSBezierPath *p=[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x,y,w,h) xRadius:r yRadius:r];
        [ink(c) set]; if(stroke>0){p.lineWidth=stroke; [p stroke];}else [p fill];
    }];
}
void lb_clip(double x,double y,double w,double h) {
    [nextFrame addObject:^{
        if(w>0){[NSGraphicsContext saveGraphicsState]; NSRectClip(NSMakeRect(x,y,w,h));}
        else [NSGraphicsContext restoreGraphicsState];
    }];
}
void lb_line(double x,double y,double a,double b,double d,double e,double u,double v,double width,uint32_t color,bool dash) {
    if(svg){
        [svg appendFormat:@"<path fill='none' stroke='#%06x' stroke-width='%g' stroke-linecap='round' %@ d='M%g,%g C%g,%g %g,%g %g,%g'/>",color&0xffffff,width,dash?@"stroke-dasharray='5 4'":@"",x,y,a,b,d,e,u,v];return;
    }
    [nextFrame addObject:^{
        NSBezierPath *p=[NSBezierPath bezierPath]; [p moveToPoint:NSMakePoint(x,y)];
        [p curveToPoint:NSMakePoint(u,v) controlPoint1:NSMakePoint(a,b) controlPoint2:NSMakePoint(d,e)];
        p.lineWidth=width; p.lineCapStyle=NSLineCapStyleRound;
        if(dash) [p setLineDash:(CGFloat[]){5,4} count:2 phase:0];
        [ink(color) setStroke]; [p stroke];
    }];
}
static NSFont *font(double size,bool bold) {return [NSFont systemFontOfSize:size weight:bold?NSFontWeightSemibold:NSFontWeightRegular];}
double lb_measure(SLICE(t), double size,bool bold) {
    @autoreleasepool {return [TXT(t) sizeWithAttributes:@{NSFontAttributeName:font(size,bold)}].width;}
}
// Use the same font and cluster boundaries for layout, display and export.
// Keep every grapheme, including joined emoji and accented characters.
uint64_t lb_wrap(SLICE(t),double size,bool bold,double width) {
    @autoreleasepool {
        NSString *source=[TXT(t) stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
        NSMutableArray *lines=[NSMutableArray array];
        for(NSString *part in [source componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]){
            if(!part.length){[lines addObject:@""];continue;}
            NSAttributedString *text=[[NSAttributedString alloc]initWithString:part attributes:@{NSFontAttributeName:font(size,bold)}];
            CTTypesetterRef setter=CTTypesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
            for(NSUInteger i=0;i<part.length;){
                CFIndex n=CTTypesetterSuggestLineBreak(setter,i,width);
                NSRange cluster=[part rangeOfComposedCharacterSequenceAtIndex:i];
                NSUInteger end=MAX(i+n,NSMaxRange(cluster));
                if(end<part.length){
                    NSRange next=[part rangeOfComposedCharacterSequenceAtIndex:end];
                    if(next.location>i)end=next.location;
                }
                [lines addObject:[part substringWithRange:NSMakeRange(i,end-i)]];
                i=end;
            }
            CFRelease(setter);
        }
        return stringResult([lines componentsJoinedByString:@"\n"]);
    }
}
// Reuse shaped single lines while the viewport moves. Keep placement, tint
// and selection out of the cache. AppKit still handles clipped captions.
static id shapedLine(NSString *s,NSFont *f) {
    if(!s.length || s.length>256 || [s rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound)return nil;
    static NSCache *lines;
    if(!lines){lines=[NSCache new];lines.countLimit=512;}
    NSArray *key=@[s,f];
    id cached=[lines objectForKey:key];
    if(!cached){
        NSAttributedString *text=[[NSAttributedString alloc] initWithString:s attributes:@{
            NSFontAttributeName:f, (__bridge NSString *)kCTForegroundColorFromContextAttributeName:@YES}];
        cached=CFBridgingRelease(CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text));
        if(cached)[lines setObject:cached forKey:key];
    }
    return cached;
}
static void drawText(SLICE(t),double x,double y,double w,double h,double size,uint32_t c,bool bold,bool center,BOOL middle) {
    NSString *s=TXT(t);
    if(svg){
        [svg appendFormat:@"<text x='%g' y='%g' fill='#%06x' text-anchor='%@' font-family='system-ui,sans-serif' font-weight='%d' font-size='%g'>%@</text>",x+(center?w/2:0),y+h/2+size*0.35,c&0xffffff,center?@"middle":@"start",bold?600:400,size,xmlText(s)];return;
    }
    NSFont *f=font(size,bold);
    double line=ceil(f.ascender-f.descender+f.leading)+2;
    double top=y+floor((h-line)/2);
    id shaped=shapedLine(s,f);
    double width=shaped ? CTLineGetTypographicBounds((__bridge CTLineRef)shaped,NULL,NULL,NULL) : 0;
    if(shaped && width<=w){
        [nextFrame addObject:^{
            CGContextRef ctx=NSGraphicsContext.currentContext.CGContext;
            CGContextSaveGState(ctx);
            [ink(c) setFill];
            CGContextTranslateCTM(ctx,x+(center?(w-width)/2:0),top+ceil(f.ascender));
            CGContextScaleCTM(ctx,1,-1);
            CGAffineTransform savedText=CGContextGetTextMatrix(ctx);
            CGContextSetTextMatrix(ctx,CGAffineTransformIdentity);
            CGContextSetTextPosition(ctx,0,0);
            CTLineDraw((__bridge CTLineRef)shaped,ctx);
            CGContextSetTextMatrix(ctx,savedText);
            CGContextRestoreGState(ctx);
        }];
        return;
    }
    [nextFrame addObject:^{
        NSMutableParagraphStyle *p=[NSMutableParagraphStyle new]; p.lineBreakMode=middle ? NSLineBreakByTruncatingMiddle : NSLineBreakByTruncatingTail;
        if(center) p.alignment=NSTextAlignmentCenter;
        [s drawInRect:NSMakeRect(x,top,w,line+2) withAttributes:@{NSFontAttributeName:f,NSForegroundColorAttributeName:ink(c),NSParagraphStyleAttributeName:p}];
    }];
}
void lb_text(SLICE(t),double x,double y,double w,double h,double size,uint32_t c,bool bold,bool center) {
    drawText(t,tLen,x,y,w,h,size,c,bold,center,NO);
}
void lb_caption(SLICE(t),double x,double y,double w,double h,double size,uint32_t c,bool bold,bool center) {
    drawText(t,tLen,x,y,w,h,size,c,bold,center,YES);
}
void lb_fade(double x,double y,double w,double h,uint32_t c,bool right) {
    [nextFrame addObject:^{
        NSColor *base=ink(c);
        NSGradient *fade=[[NSGradient alloc] initWithStartingColor:base endingColor:[base colorWithAlphaComponent:0]];
        [fade drawInRect:NSMakeRect(x,y,w,h) angle:right ? 180 : 0];
    }];
}
void lb_image(SLICE(t),double x,double y,double w,double h,uint32_t color,bool data) {
    NSString *key=TXT(t);
    if(svg){
        NSData *bytes=[[NSData alloc]initWithBase64EncodedString:key options:0];
        if(data && bytes.length>8 && !memcmp(bytes.bytes,"\x89PNG\r\n\x1a\n",8)) [svg appendFormat:@"<image x='%g' y='%g' width='%g' height='%g' href='data:image/png;base64,%@'/>",x,y,w,h,[bytes base64EncodedStringWithOptions:0]];
        return;
    }
    NSImage *im=[images objectForKey:key];
    if(!im){
        im=data?[[NSImage alloc]initWithData:[[NSData alloc]initWithBase64EncodedString:key options:0]]:[[NSImage alloc]initWithContentsOfFile:[assetRoot stringByAppendingPathComponent:key]];
        if(!im) return;
        if(!data && [key isEqual:@"brand/limbri.png"]){
            const int w=304,h=152;
            NSBitmapImageRep *mask=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:w*4 bitsPerPixel:32];
            CGColorSpaceRef cs=CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx=CGBitmapContextCreate(mask.bitmapData,w,h,8,w*4,cs,(CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            CGColorSpaceRelease(cs);
            if(ctx){
                CGContextSetInterpolationQuality(ctx,kCGInterpolationHigh);
                CGContextDrawImage(ctx,CGRectMake(0,0,w,h),[im CGImageForProposedRect:NULL context:nil hints:nil]);
                CGContextRelease(ctx);
                unsigned char *pixels=mask.bitmapData;
                for(int i=0;i<w*h;i++){
                    int lum=pixels[4*i];
                    pixels[4*i]=pixels[4*i+1]=pixels[4*i+2]=0;
                    pixels[4*i+3]=MIN(255,MAX(0,(248-lum)*255/213));
                }
                im=[[NSImage alloc]initWithSize:NSMakeSize(w,h)];[im addRepresentation:mask];
            }
        }
        [images setObject:im forKey:key];
    }
    [nextFrame addObject:^{
        NSSize sz=im.size; if(sz.width<=0||sz.height<=0)return;
        double k=MIN(w/sz.width,h/sz.height);
        NSRect r=NSMakeRect(x+(w-k*sz.width)/2,y+(h-k*sz.height)/2,sz.width*k,sz.height*k);
        if(data){[im drawInRect:r];return;}
        CGContextRef ctx=NSGraphicsContext.currentContext.CGContext;
        CGContextSaveGState(ctx); CGContextBeginTransparencyLayerWithRect(ctx,r,NULL);
        [im drawInRect:r];
        [ink(color) set]; NSRectFillUsingOperation(r,NSCompositingOperationSourceIn);
        CGContextEndTransparencyLayer(ctx); CGContextRestoreGState(ctx);
    }];
}
void lb_edit(SLICE(text),double x,double y,double w,double h,double size,bool bold,uint32_t color,bool begin) {
    @autoreleasepool {
        if(begin && !field) {
            field=[[NSTextField alloc] initWithFrame:NSZeroRect];
            field.bezeled=NO; field.bordered=NO; field.drawsBackground=NO;
            field.focusRingType=NSFocusRingTypeNone;
            field.usesSingleLineMode=YES;
            field.cell.scrollable=YES;
            field.alignment=NSTextAlignmentCenter;
            field.stringValue=TXT(text);
            field.font=font(size,bold);
            field.delegate=surface;
        }else if(!field || begin)return;
        // A redraw may reposition the field, but must not replace marked text
        // or change the user's selection while an IME is composing.
        NSColor *fg=ink(color);
        // AppKit uses the field's appearance for the inactive selection too.
        // A light canvas can have a dark topic and vice versa.
        if(begin)field.appearance=[NSAppearance appearanceNamed:fg.brightnessComponent>0.7 ?
            NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        if(![field.textColor isEqual:fg])field.textColor=fg;
        CGFloat height=ceil(field.cell.cellSize.height);
        NSRect rect=NSMakeRect(round(x),round(y+(h-height)/2),round(w),height);
        if(!NSEqualRects(rect,field.frame))field.frame=rect;
        if(begin){
            [surface addSubview:field];
            [window makeFirstResponder:field];
            [[field currentEditor] selectAll:nil];
        }
        NSTextView *editor=(NSTextView *)field.currentEditor;
        editor.drawsBackground=NO;
        editor.insertionPointColor=fg;
        if(begin)editor.selectedTextAttributes=@{
            NSForegroundColorAttributeName:fg,
            NSBackgroundColorAttributeName:ink(fg.brightnessComponent>0.7 ? 0x355481 : 0xbcdcff)
        };
    }
}
uint64_t lb_edited(void) {return stringResult(editValue);}
// The popover, selection and tag changes live in Blood. AppKit owns composition.
uint64_t lb_query(uint64_t mode,SLICE(t),double x,double y,double width) {
    if(mode==0){
        if(!findField)return 0;
        BOOL focused=findField.currentEditor!=nil;
        [findField removeFromSuperview];findField=nil;
        if(focused && !field && !tagField)[window makeFirstResponder:surface];
    }else if(mode==1 && surface){
        BOOL initial=findField==nil;
        if(initial){
            findField=[[NSTextField alloc]initWithFrame:NSZeroRect];
            findField.bordered=NO;findField.bezeled=NO;findField.drawsBackground=NO;
            findField.usesSingleLineMode=YES;findField.focusRingType=NSFocusRingTypeNone;
            findField.placeholderString=localized(@"查找主题",@"Find topics");findField.font=[NSFont systemFontOfSize:13];
            findField.stringValue=TXT(t);findField.delegate=surface;
            [surface addSubview:findField];
        }
        NSRect rect=NSMakeRect(round(x),round(y),round(width),20);
        if(!NSEqualRects(rect,findField.frame))findField.frame=rect;
        if(initial){[window makeFirstResponder:findField];[findField.currentEditor selectAll:nil];}
    }else if(mode==2 && findField){
        return stringResult(findField.currentEditor.string ?: findField.stringValue);
    }else if(mode==3 && findField){
        [window makeFirstResponder:findField];[findField.currentEditor selectAll:nil];
    }
    return 0;
}
uint64_t lb_match_text(SLICE(text), SLICE(query)) {
    if(!queryLen || !textLen)return 0;
    @autoreleasepool {
        NSString *s=TXT(text);
        NSRange m=[s rangeOfString:TXT(query) options:NSCaseInsensitiveSearch];
        if(m.location==NSNotFound)return 0;
        NSUInteger start=m.location>6 ? m.location-6 : 0;
        NSRange span=[s rangeOfComposedCharacterSequencesForRange:NSMakeRange(start,MIN(s.length-start,64))];
        NSString *part=[[s substringWithRange:span] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        return stringResult(span.location?[@"…" stringByAppendingString:part]:part);
    }
}
uint64_t lb_tag_entry(uint64_t mode,double x,double y) {
    if(mode==0) {
        [tagField removeFromSuperview];tagField=nil;
        if(!field)[window makeFirstResponder:surface];
    }else if(mode==1) {
        BOOL initial=tagField==nil;
        if(initial){
            tagField=[[NSTextField alloc] initWithFrame:NSZeroRect];
            tagField.placeholderString=localized(@"添加标签，逗号分隔",@"Tags, separated by commas");
            tagField.bezeled=NO;tagField.bordered=NO;tagField.drawsBackground=NO;
            tagField.focusRingType=NSFocusRingTypeNone;tagField.usesSingleLineMode=YES;
            tagField.delegate=surface;tagField.font=[NSFont systemFontOfSize:13];
            [surface addSubview:tagField];
        }
        NSRect rect=NSMakeRect(round(x),round(y),176,20);
        if(!NSEqualRects(rect,tagField.frame))tagField.frame=rect;
        if(initial || !tagField.currentEditor)[window makeFirstResponder:tagField];
    }else if(mode==2 && tagField){
        NSTextView *editor=(NSTextView *)tagField.currentEditor;
        if(editor.hasMarkedText)return 0;
        NSString *value=[editor.string copy] ?: tagField.stringValue;
        tagField.stringValue=@"";
        if(editor)editor.string=@"";
        return stringResult(value);
    }
    return 0;
}
uint64_t lb_prompt(SLICE(title),SLICE(value),bool secret) {
    @autoreleasepool {
        NSAlert *a=[NSAlert new]; a.messageText=TXT(title);
        NSTextField *f=secret?[NSSecureTextField new]:[NSTextField new];
        f.frame=NSMakeRect(0,0,340,26); f.stringValue=TXT(value); a.accessoryView=f;
        [a addButtonWithTitle:localized(@"确定",@"OK")]; [a addButtonWithTitle:localized(@"取消",@"Cancel")];
        a.window.initialFirstResponder=f;
        if([a runModal]!=NSAlertFirstButtonReturn) return 0;
        return stringResult(f.stringValue)+1;
    }
}
uint64_t lb_ask(SLICE(title),SLICE(detail),SLICE(choices)) {
    @autoreleasepool {
        NSAlert *a=[NSAlert new]; a.messageText=TXT(title); a.informativeText=TXT(detail);
        for(NSString *label in [TXT(choices) componentsSeparatedByString:@"|"]) [a addButtonWithTitle:label];
        return [a runModal]-NSAlertFirstButtonReturn;
    }
}
uint64_t lb_choose(bool save,SLICE(ext),SLICE(name)) {
    @autoreleasepool {
        NSSavePanel *panel=save?[NSSavePanel savePanel]:[NSOpenPanel openPanel];
        NSMutableArray *types=[NSMutableArray array];
        for(NSString *s in [TXT(ext) componentsSeparatedByString:@"|"]) {
            UTType *type=[UTType typeWithFilenameExtension:s]; if(type) [types addObject:type];
        }
        panel.allowedContentTypes=types;
        if(save) panel.nameFieldStringValue=TXT(name);
        return [panel runModal]==NSModalResponseOK?stringResult(panel.URL.path):0;
    }
}
void lb_window(uint64_t op,SLICE(value)) {
    @autoreleasepool {
        switch(op){
            case 0: [window toggleFullScreen:nil];break;
            case 1: window.documentEdited=[TXT(value) length]>0;break;
            case 2: window.appearance=[TXT(value) length]?[NSAppearance appearanceNamed:TXT(value)]:nil;settings.appearance=window.appearance;break;
            case 3: [window performWindowDragWithEvent:NSApp.currentEvent];break;
            case 4: {
                NSURL *url=[NSURL URLWithString:TXT(value)];
                if([@[@"https",@"http"] containsObject:url.scheme.lowercaseString] && url.host.length)
                    [NSWorkspace.sharedWorkspace openURL:url];
                break;
            }
            case 5: [window orderOut:nil];break;
        }
    }
}
uint64_t lb_paste(void) {return stringResult([NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString]);}
void lb_clipboard(SLICE(t)) {
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:TXT(t) forType:NSPasteboardTypeString];
}
uint64_t lb_arg(uint64_t n) {
    NSArray *args=NSProcessInfo.processInfo.arguments;
    return n<args.count?stringResult(args[n]):0;
}
uint64_t lb_path(void) {
    NSString *base=NSProcessInfo.processInfo.environment[@"LIMBRI_DATA_DIR"];
    if([NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || [NSProcessInfo.processInfo.arguments containsObject:@"--preview"] || [NSProcessInfo.processInfo.arguments containsObject:@"--bench"]){
        base=[(base.length?base:NSTemporaryDirectory()) stringByAppendingPathComponent:[@"limbri-test-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        fprintf(stderr,"Test files: %s\n",base.fileSystemRepresentation);
    }
    if (!base.length) base=[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Limbri/Blood"];
    [NSFileManager.defaultManager createDirectoryAtPath:base withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:nil];
    return stringResult(base);
}
uint64_t lb_read(SLICE(file)) {
    @autoreleasepool {
        NSString *path=TXT(file);
        NSDictionary *info=[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
        if(![info.fileType isEqual:NSFileTypeRegular] || info.fileSize>128*1024*1024) return 0;
        NSData *bytes=[NSData dataWithContentsOfFile:path];
        if(!bytes||![[NSString alloc]initWithData:bytes encoding:NSUTF8StringEncoding])return 0;
        result=bytes; return bytes.length;
    }
}
bool lb_exists(SLICE(file)) { return [NSFileManager.defaultManager fileExistsAtPath:TXT(file)]; }
bool lb_write(SLICE(file), SLICE(text), bool replace) {
    @autoreleasepool {
        NSString *path=TXT(file);
        if([NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:path error:nil])return false;
        NSString *tmp=[path.stringByDeletingLastPathComponent stringByAppendingPathComponent:[@"." stringByAppendingString:NSUUID.UUID.UUIDString]];
        if(![NSFileManager.defaultManager createFileAtPath:tmp contents:[NSData dataWithBytes:text length:textLen] attributes:@{NSFilePosixPermissions:@0600}]) return false;
        int rc=renamex_np(tmp.fileSystemRepresentation,path.fileSystemRepresentation,replace?0:RENAME_EXCL);
        if(rc) unlink(tmp.fileSystemRepresentation);
        return rc==0;
    }
}
uint64_t lb_uuid(void) { @autoreleasepool {return stringResult(NSUUID.UUID.UUIDString.lowercaseString);} }
static NSString *thumbnailData(NSURL *url) {
    @autoreleasepool {
        if([NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil].fileSize>16*1024*1024)return 0;
        CGImageSourceRef src=CGImageSourceCreateWithURL((__bridge CFURLRef)url,NULL);
        if(!src) return 0;
        NSDictionary *opts=@{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,(id)kCGImageSourceThumbnailMaxPixelSize:@480,(id)kCGImageSourceCreateThumbnailWithTransform:@YES};
        CGImageRef img=CGImageSourceCreateThumbnailAtIndex(src,0,(__bridge CFDictionaryRef)opts);
        CFRelease(src); if(!img)return 0;
        NSBitmapImageRep *rep=[[NSBitmapImageRep alloc]initWithCGImage:img];CGImageRelease(img);
        return [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] base64EncodedStringWithOptions:0];
    }
}
uint64_t lb_thumbnail(SLICE(file)) {
    @autoreleasepool {
        NSString *data=thumbnailData([NSURL fileURLWithPath:TXT(file)]);
        return data ? stringResult(data) : 0;
    }
}
bool lb_render(SLICE(file),double w,double h) {
    bool ok=false;
    if(svg){
        [svg appendString:@"</svg>"];
        ok=[svg writeToFile:TXT(file) atomically:YES encoding:NSUTF8StringEncoding error:nil];
        svg=nil;nextFrame=nil;objc_autoreleasePoolPop(pool);pool=NULL;return ok;
    }
    if(w>0&&h>0&&w*h<32000000&&w<=16384&&h<=16384){
        if([TXT(file).pathExtension.lowercaseString isEqual:@"pdf"]) {
            NSMutableData *bytes=[NSMutableData data];
            CGDataConsumerRef consumer=CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)bytes);
            CGRect page=CGRectMake(0,0,w,h);
            CGContextRef pdf=CGPDFContextCreate(consumer,&page,NULL);
            CGDataConsumerRelease(consumer);
            if(pdf) {
                CGPDFContextBeginPage(pdf,NULL);
                [NSGraphicsContext saveGraphicsState];
                NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:pdf flipped:YES];
                CGContextTranslateCTM(pdf,0,h); CGContextScaleCTM(pdf,1,-1);
                for(void (^paint)(void) in nextFrame) paint();
                [NSGraphicsContext restoreGraphicsState];
                CGPDFContextEndPage(pdf); CGPDFContextClose(pdf); CGContextRelease(pdf);
                ok=[bytes writeToFile:TXT(file) atomically:YES];
            }
            nextFrame=nil;objc_autoreleasePoolPop(pool);pool=NULL;return ok;
        }
        NSBitmapImageRep *rep=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:ceil(w) pixelsHigh:ceil(h) bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSGraphicsContext *ctx=[NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        if(ctx){
            [NSGraphicsContext saveGraphicsState];
            NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:ctx.CGContext flipped:YES];
            CGContextTranslateCTM(ctx.CGContext,0,ceil(h)); CGContextScaleCTM(ctx.CGContext,1,-1);
            for(void (^paint)(void) in nextFrame) paint();
            [NSGraphicsContext restoreGraphicsState];
            NSData *png=[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            if(!fileLen && png) {
                [NSPasteboard.generalPasteboard clearContents];
                ok=[NSPasteboard.generalPasteboard setData:png forType:NSPasteboardTypePNG];
            }else ok=[png writeToFile:TXT(file) atomically:YES];
        }
    }
    nextFrame=nil; objc_autoreleasePoolPop(pool); pool=NULL;
    return ok;
}
void lb_prepare(SLICE(folder)) {
    assetRoot=assetFolder(TXT(folder));
    images=[NSCache new]; images.countLimit=96;
    [NSApplication sharedApplication];
}
uint64_t lb_options(SLICE(list),double x,double y) {
    @autoreleasepool {
        NSMenu *menu=[NSMenu new]; menu.autoenablesItems=NO;
        for (NSString *s in [TXT(list) componentsSeparatedByString:@"|"]) {
            NSMenuItem *mi=[menu addItemWithTitle:s action:@selector(pickItem:) keyEquivalent:@""];
            mi.target=surface; mi.tag=menu.numberOfItems;
        }
        surface.tagValue=0;
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(x,y) inView:settings ? settings.contentView : surface];
        return surface.tagValue;
    }
}
uint64_t lb_list(SLICE(dir), SLICE(prefix)) {
    @autoreleasepool {
        NSString *folder=TXT(dir);
        NSMutableArray *rows=[NSMutableArray array];
        for(NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil]) {
            if(![name hasPrefix:TXT(prefix)]||![name hasSuffix:@".limbri"]||[name containsString:@"\n"])continue;
            NSDictionary *info=[NSFileManager.defaultManager attributesOfItemAtPath:[folder stringByAppendingPathComponent:name] error:nil];
            if(!info.fileModificationDate)continue;
            [rows addObject:@[info.fileModificationDate,name,@(info.fileSize)]];
        }
        [rows sortUsingComparator:^NSComparisonResult(NSArray *a,NSArray *b){return [b[0] compare:a[0]];}];
        NSMutableArray *lines=[NSMutableArray array];
        for(NSArray *row in rows) [lines addObject:[NSString stringWithFormat:@"%@\t%@\t%@",row[1],[NSDateFormatter localizedStringFromDate:row[0] dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterMediumStyle],row[2]]];
        return stringResult([lines componentsJoinedByString:@"\n"]);
    }
}
// Only read archive members into bounded buffers. No extraction on the filesystem.
struct archive; struct archive_entry;
extern struct archive *archive_read_new(void);
extern int archive_read_support_format_zip(struct archive *);
extern int archive_read_open_filename(struct archive *,const char *,size_t);
extern int archive_read_next_header(struct archive *,struct archive_entry **);
extern const char *archive_entry_pathname(struct archive_entry *);
extern int64_t archive_entry_size(struct archive_entry *);
extern ssize_t archive_read_data(struct archive *,void *,size_t);
extern int archive_read_free(struct archive *);
// Rasterize only a small, self-contained subset of SVG. Reject active content,
// document types, external references, stylesheets and unbounded viewports.
@interface VectorCheck : NSObject <NSXMLParserDelegate>
@property NSUInteger count;
@property NSUInteger depth;
@property BOOL root;
@end
@implementation VectorCheck
- (void)parser:(NSXMLParser *)p didStartElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)qual attributes:(NSDictionary *)attrs {
    NSArray *elements=@[@"svg",@"g",@"path",@"rect",@"circle",@"ellipse",@"line",@"polyline",@"polygon",@"title",@"desc",@"text",@"tspan"];
    if(++self.count>4096 || ++self.depth>32 || ![elements containsObject:name]){[p abortParsing];return;}
    if(self.count==1)self.root=[name isEqual:@"svg"];
    NSArray *keys=@[@"xmlns",@"viewBox",@"version",@"id",@"x",@"y",@"x1",@"x2",@"y1",@"y2",@"cx",@"cy",@"r",@"rx",@"ry",@"d",@"points",@"width",@"height",@"fill",@"fill-rule",@"stroke",@"stroke-width",@"stroke-linecap",@"stroke-linejoin",@"opacity",@"fill-opacity",@"stroke-opacity",@"transform",@"font-size",@"text-anchor"];
    for(NSString *key in attrs){
        NSString *v=attrs[key];
        if(![keys containsObject:key] || [v.lowercaseString containsString:@"url"] || [v containsString:@"\\"] ||
           (([key isEqual:@"width"]||[key isEqual:@"height"]) && (!(v.doubleValue>=0) || v.doubleValue>8192))){
            [p abortParsing];return;
        }
    }
}
- (void)parser:(NSXMLParser *)p didEndElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)qual {self.depth--;}
- (void)parser:(NSXMLParser *)p foundProcessingInstructionWithTarget:(NSString *)target data:(NSString *)data {[p abortParsing];}
@end
static NSData *vectorPNG(NSData *data) {
    if(!data.length || data.length>1048576)return nil;
    NSString *text=[[NSString alloc]initWithData:data encoding:NSUTF8StringEncoding];
    if(!text || [text containsString:@"<!"] || memchr(data.bytes,0,data.length))return nil;
    NSXMLParser *parser=[[NSXMLParser alloc]initWithData:data];
    VectorCheck *check=[VectorCheck new];parser.delegate=check;parser.shouldResolveExternalEntities=NO;
    if(![parser parse] || !check.root)return nil;
    NSImage *im=[[NSImage alloc]initWithData:data];
    NSSize size=im.size;
    if(!(size.width>0&&size.width<=8192&&size.height>0&&size.height<=8192))return nil;
    double z=480.0/MAX(size.width,size.height);
    NSInteger w=MAX(1,ceil(size.width*z)),h=MAX(1,ceil(size.height*z));
    NSBitmapImageRep *rep=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [im drawInRect:NSMakeRect(0,0,w,h)];
    [NSGraphicsContext restoreGraphicsState];
    return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

uint64_t lb_zip(SLICE(file),SLICE(entry),bool image) {
    @autoreleasepool {
        struct archive *a=archive_read_new();
        if(!a)return 0;
        archive_read_support_format_zip(a);
        NSData *found=nil;
        NSString *wanted=TXT(entry);
        if(!archive_read_open_filename(a,TXT(file).fileSystemRepresentation,16384)) {
            struct archive_entry *e;
            int count=0;
            while(++count<10000 && !archive_read_next_header(a,&e)) {
                const char *path=archive_entry_pathname(e);
                if(!path || strcmp(path,wanted.UTF8String))continue;
                int64_t n=archive_entry_size(e);
                if(n<=0 || n>16777216)break;
                NSMutableData *buf=[NSMutableData dataWithLength:n];
                char extra;
                if(archive_read_data(a,buf.mutableBytes,n)==n && archive_read_data(a,&extra,1)==0) found=buf;
                break;
            }
        }
        archive_read_free(a);
        if(image && found.length<8)return 0;
        if(image && [TXT(entry).pathExtension.lowercaseString isEqual:@"svg"]){
            return stringResult([vectorPNG(found) base64EncodedStringWithOptions:0]);
        }
        if(image){
            const unsigned char *b=found.bytes;
            if(memcmp(b,"\x89PNG\r\n\x1a\n",8) && !(b[0]==0xff && b[1]==0xd8))return 0;
            CGImageSourceRef src=CGImageSourceCreateWithData((__bridge CFDataRef)found,NULL);
            if(!src)return 0;
            NSDictionary *opts=@{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,(id)kCGImageSourceThumbnailMaxPixelSize:@480,(id)kCGImageSourceCreateThumbnailWithTransform:@YES};
            CGImageRef img=CGImageSourceCreateThumbnailAtIndex(src,0,(__bridge CFDictionaryRef)opts);
            CFRelease(src);if(!img)return 0;
            NSBitmapImageRep *rep=[[NSBitmapImageRep alloc]initWithCGImage:img];CGImageRelease(img);
            return stringResult([[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] base64EncodedStringWithOptions:0]);
        }
        if(!found || ![[NSString alloc]initWithData:found encoding:NSUTF8StringEncoding])return 0;
        result=found;return result.length;
    }
}
@interface Outlines:NSObject<NSXMLParserDelegate>
@property NSMutableArray *rows;
@property NSInteger level;
@property BOOL body;
@end
@implementation Outlines
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)qual attributes:(NSDictionary *)attrs {
    if([name isEqual:@"body"])self.body=YES;
    if(self.body&&[name isEqual:@"outline"]){
        if(++self.level>60||self.rows.count>=20000){[parser abortParsing];return;}
        [self.rows addObject:@{@"depth":@(self.level),@"title":attrs[@"text"]?:attrs[@"title"]?:@"",@"note":attrs[@"_note"]?:@"",@"link":attrs[@"htmlUrl"]?:attrs[@"url"]?:@""}];
    }
}
- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)qual {
    if([name isEqual:@"body"])self.body=NO;
    if(self.body&&[name isEqual:@"outline"])self.level--;
}
@end
uint64_t lb_xml(SLICE(t)) {
    @autoreleasepool {
        if(!tLen || tLen>16777216 || [TXT(t) containsString:@"<!DOCTYPE"] || [TXT(t) containsString:@"<!ENTITY"] || memchr(t,0,tLen))return 0;
        NSXMLParser *p=[[NSXMLParser alloc]initWithData:[NSData dataWithBytes:t length:tLen]];
        Outlines *d=[Outlines new]; d.rows=[NSMutableArray array];
        p.delegate=d;p.shouldResolveExternalEntities=NO;
        if(![p parse] || !d.rows.count)return 0;
        result=[NSJSONSerialization dataWithJSONObject:d.rows options:0 error:nil];
        return result.length;
    }
}
static NSDictionary *credential(NSString *endpoint) {
    return @{(id)kSecClass:(id)kSecClassGenericPassword,(id)kSecAttrService:@"app.limbri.blood.ai",(id)kSecAttrAccount:endpoint};
}
bool lb_key(SLICE(endpoint)) {
    @autoreleasepool {
        if(!lb_prompt((const uint8_t *)"API Key",7,NULL,0,true))return false;
        NSData *secret=result; result=nil;
        NSDictionary *query=credential(TXT(endpoint));
        if(!secret.length) {
            OSStatus status=SecItemDelete((__bridge CFDictionaryRef)query);
            return status==errSecSuccess || status==errSecItemNotFound;
        }
        NSDictionary *data=@{(id)kSecValueData:secret};
        OSStatus status=SecItemUpdate((__bridge CFDictionaryRef)query,(__bridge CFDictionaryRef)data);
        if(status!=errSecItemNotFound)return status==errSecSuccess;
        NSMutableDictionary *item=query.mutableCopy;[item addEntriesFromDictionary:data];
        return SecItemAdd((__bridge CFDictionaryRef)item,NULL)==errSecSuccess;
    }
}
@interface Response:NSObject<NSURLSessionDataDelegate>
@property NSMutableData *data;
@property BOOL success;
@property uint64_t token;
@end
static NSURLSession *client;
static NSData *response;
static uint64_t requestToken;
@implementation Response
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)r newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))complete {complete(nil);}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)r completionHandler:(void (^)(NSURLSessionResponseDisposition))complete {
    self.success=[(NSHTTPURLResponse *)r statusCode]==200;
    complete(self.success?NSURLSessionResponseAllow:NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)chunk {
    if(self.data.length+chunk.length>65536){self.success=NO;[task cancel];}else [self.data appendData:chunk];
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if(self.token!=requestToken)return;
    response=self.success&&!error?self.data:nil;
    [s finishTasksAndInvalidate];client=nil;
    post((Input){.kind=12,.key=self.token});
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}
@end
uint64_t lb_request(SLICE(endpoint),SLICE(body)) {
    @autoreleasepool {
        requestToken++;[client invalidateAndCancel];client=nil;response=nil;
        if(!endpointLen)return 0;
        NSURL *url=[NSURL URLWithString:TXT(endpoint)];
        BOOL local=[@[@"localhost",@"127.0.0.1",@"::1",@"[::1]"] containsObject:url.host.lowercaseString];
        if(!url.host.length || url.user || url.password || url.query || url.fragment || !([url.scheme isEqual:@"https"] || (local && [url.scheme isEqual:@"http"])))return 0;
        NSMutableDictionary *query=[credential(TXT(endpoint)) mutableCopy];
        query[(id)kSecReturnData]=@YES;
        CFTypeRef found=NULL;
        OSStatus status=SecItemCopyMatching((__bridge CFDictionaryRef)query,&found);
        if(status!=errSecSuccess && !(local && status==errSecItemNotFound))return 0;
        NSData *secret=CFBridgingRelease(found);
        NSMutableURLRequest *req=[NSMutableURLRequest requestWithURL:url];
        req.HTTPMethod=@"POST";req.HTTPBody=[NSData dataWithBytes:body length:bodyLen];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        if(secret.length){
            NSString *key=[[NSString alloc]initWithData:secret encoding:NSUTF8StringEncoding];
            if(!key || [key rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound)return 0;
            [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
        }
        Response *delegate=[Response new];delegate.data=[NSMutableData data];delegate.token=requestToken;
        NSURLSessionConfiguration *cfg=NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.timeoutIntervalForResource=30;cfg.HTTPCookieStorage=nil;cfg.URLCredentialStorage=nil;
        client=[NSURLSession sessionWithConfiguration:cfg delegate:delegate delegateQueue:NSOperationQueue.mainQueue];
        [[client dataTaskWithRequest:req] resume];return requestToken;
    }
}
uint64_t lb_response(void) {result=response;response=nil;return result.length;}
// One writer per recovery slot. Serialize background snapshots and flush on leave.
#import <sys/file.h>
static dispatch_queue_t writer;
static uint64_t epoch;
bool lb_lock(SLICE(folder)) {
    NSString *path=[TXT(folder) stringByAppendingPathComponent:@"session.lock"];
    int fd=open(path.fileSystemRepresentation,O_CREAT|O_RDWR|O_NOFOLLOW,0600);
    if(fd<0)return false;
    if(flock(fd,LOCK_EX|LOCK_NB)!=0){close(fd);return false;}
    writer=dispatch_queue_create("app.limbri.recovery",DISPATCH_QUEUE_SERIAL);
    return true;
}
void lb_recover(SLICE(file),SLICE(text)) {
    NSData *bytes=[NSData dataWithBytes:text length:textLen];
    NSData *path=[NSData dataWithBytes:file length:fileLen];
    uint64_t seq=__atomic_add_fetch(&epoch,1,__ATOMIC_RELEASE);
    dispatch_block_t block=^{
        if(seq!=__atomic_load_n(&epoch,__ATOMIC_ACQUIRE))return;
        if(!lb_write(path.bytes,path.length,bytes.bytes,bytes.length,true)){
            dispatch_async(dispatch_get_main_queue(),^{post((Input){.kind=13});});
        }
    };
    if(!writer)block();
    else if(textLen)dispatch_async(writer,block);
    else dispatch_sync(writer,block);
}
void lb_flush(void){if(writer)dispatch_sync(writer,^{});}
bool lb_trim(SLICE(folder),SLICE(name)) {
    NSString *base=TXT(name);
    if(![base hasPrefix:@"v-"]||![base hasSuffix:@".limbri"]||![base isEqual:base.lastPathComponent])return false;
    return unlink([TXT(folder) stringByAppendingPathComponent:base].fileSystemRepresentation)==0;
}


void lb_type(void) {
    if(typing && field) [[field currentEditor] keyDown:typing];
    typing=nil;
}
// A flipped bitmap destination for integration tests, avoiding file and PNG costs.
double lb_frame(double width,double height) {
    static NSBitmapImageRep *bitmap;
    if(!bitmap)bitmap=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext *ctx=[NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:ctx.CGContext flipped:YES];
    CGContextTranslateCTM(ctx.CGContext,0,height);CGContextScaleCTM(ctx.CGContext,1,-1);
    for(void (^paint)(void) in nextFrame)paint();
    [NSGraphicsContext restoreGraphicsState];
    nextFrame=nil;objc_autoreleasePoolPop(pool);pool=NULL;
    return 0;
}
void lb_log(SLICE(text)){fprintf(stderr,"%.*s\n",(int)textLen,(const char *)text);}
// Post a normal NSEvent to the hidden test window. Do not synthesize system input.
void lb_point(uint64_t phase,double x,double y,uint64_t mods) {
    NSEventType t=phase==2?NSEventTypeLeftMouseDown:phase==3?NSEventTypeLeftMouseDragged:NSEventTypeLeftMouseUp;
    NSEvent *e=[NSEvent mouseEventWithType:t location:[surface convertPoint:NSMakePoint(x,y) toView:nil] modifierFlags:(mods&1?NSEventModifierFlagCommand:0)|(mods&4?NSEventModifierFlagOption:0) timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil eventNumber:1 clickCount:1 pressure:1];
    if(phase==2)[surface mouseDown:e];else if(phase==3)[surface mouseDragged:e];else [surface mouseUp:e];
}
uint64_t lb_asset(SLICE(name)) {
    NSString *p=[assetRoot stringByAppendingPathComponent:TXT(name)];
    return lb_read((const uint8_t *)p.UTF8String,strlen(p.UTF8String));
}

void lb_settings(bool open){
    if(!open){
        [settings orderOut:nil];[window removeChildWindow:settings];
        settings=nil;frame=[previous mutableCopy];previous=nil;
        if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]) [window makeKeyAndOrderFront:nil];return;
    }
    previous=frame;
    NSRect rect=NSMakeRect(0,0,640,480);
    settings=[[NSPanel alloc]initWithContentRect:rect styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
    settings.titleVisibility=NSWindowTitleHidden;settings.titlebarAppearsTransparent=YES;
    settings.title=localized(@"设置",@"Settings");settings.delegate=surface;settings.appearance=window.appearance;
    settings.contentView=[[Surface alloc]initWithFrame:rect];
    settings.movableByWindowBackground=YES;
    [settings makeFirstResponder:settings.contentView];
    [window addChildWindow:settings ordered:NSWindowAbove];
    [settings setFrameOrigin:NSMakePoint(NSMidX(window.frame)-320,NSMidY(window.frame)-240)];
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]) [settings makeKeyAndOrderFront:nil];
}
uint64_t lb_checks(SLICE(rows),uint64_t bits){
    @autoreleasepool {
        NSArray *labels=[TXT(rows) componentsSeparatedByString:@"\n"];
        NSInteger count=MIN(labels.count,40);
        NSAlert *panel=[NSAlert new];panel.messageText=localized(@"预览",@"Preview");
        [panel addButtonWithTitle:localized(@"应用",@"Apply")];[panel addButtonWithTitle:localized(@"取消",@"Cancel")];
        NSScrollView *scroll=[[NSScrollView alloc]initWithFrame:NSMakeRect(0,0,360,MIN(320,32*count))];
        scroll.hasVerticalScroller=YES;
        NSView *doc=[[NSView alloc]initWithFrame:NSMakeRect(0,0,340,32*count)];
        NSMutableArray<NSButton *> *controls=[NSMutableArray array];
        for(NSInteger i=0;i<count;i++){
            NSButton *b=[NSButton checkboxWithTitle:labels[i] target:nil action:nil];
            b.frame=NSMakeRect(4,(count-i-1)*32,332,30);
            b.state=(bits & (1ULL<<i))?NSControlStateValueOn:NSControlStateValueOff;
            b.toolTip=labels[i];[doc addSubview:b];[controls addObject:b];
        }
        scroll.documentView=doc;[doc scrollPoint:NSMakePoint(0,MAX(0,32*count-320))];
        panel.accessoryView=scroll;
        if([panel runModal]!=NSAlertFirstButtonReturn)return 0;
        bits=0;
        for(NSInteger i=0;i<count;i++)if(controls[i].state==NSControlStateValueOn)bits|=1ULL<<i;
        return bits;
    }
}

// Keep image changes local to the form until the entire edit is confirmed.
@interface DetailImage : NSView
@property(copy) NSString *payload;
@property(strong) NSImageView *preview;
@property(strong) NSButton *chooseButton;
@property(strong) NSButton *removeButton;
@end
@implementation DetailImage
- (instancetype)initWithFrame:(NSRect)rect {
    if((self=[super initWithFrame:rect])){
        _preview=[[NSImageView alloc]initWithFrame:NSMakeRect(0,0,80,64)];
        _preview.imageScaling=NSImageScaleProportionallyUpOrDown;
        _chooseButton=[NSButton buttonWithTitle:localized(@"添加图片…",@"Add Image…") target:self action:@selector(replaceImage:)];
        _removeButton=[NSButton buttonWithTitle:localized(@"移除",@"Remove") target:self action:@selector(removeImage:)];
        _removeButton.frame=NSMakeRect(236,16,88,32);
        [self addSubview:_preview];[self addSubview:_chooseButton];[self addSubview:_removeButton];
    }
    return self;
}
- (void)loadImage:(NSString *)value {
    self.payload=value;
    self.preview.image=value.length?[[NSImage alloc]initWithData:[[NSData alloc]initWithBase64EncodedString:value options:0]]:nil;
    self.preview.hidden=self.removeButton.hidden=!value.length;
    self.chooseButton.title=value.length ? localized(@"替换图片…",@"Replace Image…") : localized(@"添加图片…",@"Add Image…");
    self.chooseButton.frame=NSMakeRect(value.length?88:0,16,144,32);
}
- (void)removeImage:(id)sender { [self loadImage:@""]; }
- (void)replaceImage:(id)sender {
    NSOpenPanel *panel=[NSOpenPanel openPanel];
    panel.allowedContentTypes=@[UTTypePNG,UTTypeJPEG];
    if([panel runModal]!=NSModalResponseOK)return;
    NSString *image=thumbnailData(panel.URL);
    if(image.length){[self loadImage:image];return;}
    NSAlert *error=[NSAlert new];error.messageText=localized(@"图片读取失败或超过 16 MB",@"Could not read the image. Check the format and the 16 MB size limit.");[error runModal];
}
@end
uint64_t lb_details(SLICE(data)){
    @autoreleasepool {
        NSArray *values=[NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:data length:dataLen] options:0 error:nil];
        if(![values isKindOfClass:[NSArray class]]||values.count!=4)return 0;
        NSAlert *a=[NSAlert new];a.messageText=localized(@"主题详情",@"Topic Details");
        [a addButtonWithTitle:localized(@"完成",@"Done")];[a addButtonWithTitle:localized(@"取消",@"Cancel")];
        NSView *form=[[NSView alloc]initWithFrame:NSMakeRect(0,0,400,192)];
        NSArray *labels=@[localized(@"备注",@"Note"),localized(@"链接",@"Link"),localized(@"标签",@"Tags")];
        NSMutableArray<NSTextField *> *fields=[NSMutableArray array];
        for(int i=0;i<3;i++){
            NSTextField *title=[NSTextField labelWithString:labels[i]];
            title.frame=NSMakeRect(0,160-i*40,48,24);[form addSubview:title];
            NSTextField *box=[[NSTextField alloc]initWithFrame:NSMakeRect(52,160-i*40,348,28)];
            box.stringValue=values[i];[form addSubview:box];[fields addObject:box];
        }
        NSTextField *label=[NSTextField labelWithString:localized(@"图片",@"Image")];
        label.frame=NSMakeRect(0,20,48,24);[form addSubview:label];
        DetailImage *image=[[DetailImage alloc]initWithFrame:NSMakeRect(52,0,348,64)];
        [image loadImage:values[3]];[form addSubview:image];
        a.accessoryView=form;
        fields[0].nextKeyView=fields[1];fields[1].nextKeyView=fields[2];
        a.window.initialFirstResponder=fields.firstObject;
        if([a runModal]!=NSAlertFirstButtonReturn)return 0;
        result=[NSJSONSerialization dataWithJSONObject:[[fields valueForKey:@"stringValue"] arrayByAddingObject:image.payload] options:0 error:nil];
        return result.length;
    }
}
// Check for missing or duplicated items after rebuilding the menu bar.
bool lb_language_test(void) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])return false;
    NSMenu *file=menus[1];
    NSMenuItem *save=[file itemWithTitle:localized(@"保存",@"Save")];
    NSUInteger matches=0;
    for(NSMenuItem *item in file.itemArray)if(item.tag==257)matches++;
    return [settings.title isEqual:localized(@"设置",@"Settings")] &&
        [file.title isEqual:localized(@"文件",@"File")] &&
        matches==1 && [save.keyEquivalent isEqual:@"s"] &&
        [save target]==surface && save.tag==257;
}
// Check the real window hierarchy, including the transparent title bar. Sending
// mouse events directly to Surface cannot catch a system control stealing them.
bool lb_controls_test(double x,double y) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])return false;
    [window layoutIfNeeded];
    NSView *root=window.contentView.superview;
    for(int i=0;i<3;i++){
        NSButton *b=[window standardWindowButton:windowButtons[i]];
        NSRect r=[b convertRect:b.bounds toView:surface];
        NSPoint p=[surface convertPoint:NSMakePoint(NSMidX(r),NSMidY(r)) toView:root.superview];
        if(fabs(NSMidY(r)-y)>0.5 || [root hitTest:p]!=b)return false;
    }
    return [root hitTest:[surface convertPoint:NSMakePoint(x,y) toView:root.superview]]==surface;
}
bool lb_editor_test(SLICE(file),double cx,double cy) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])return false;
    if(!field.currentEditor && !tagField.currentEditor && !findField.currentEditor)return false;
    if(field && (field.bezeled || field.bordered || field.focusRingType!=NSFocusRingTypeNone ||
        field.alignment!=NSTextAlignmentCenter || fabs(NSMidX(field.frame)-cx)>1 ||
        fabs(NSMidY(field.frame)-cy)>1))return false;
    // Include the field editor, which isn't part of the export display list.
    NSRect region=NSIntersectionRect(NSMakeRect(floor(cx)-180,floor(cy)-80,360,160),surface.bounds);
    if(findField)region=NSIntersectionRect(NSMakeRect(NSMinX(findField.frame)-32,NSMinY(findField.frame)-28,496,104),surface.bounds);
    if(tagField)region=NSIntersectionRect(NSMakeRect(NSMinX(tagField.frame)-52,NSMinY(tagField.frame)-72,344,244),surface.bounds);
    NSBitmapImageRep *rep=[surface bitmapImageRepForCachingDisplayInRect:region];
    if(!rep)return false;
    [surface cacheDisplayInRect:region toBitmapImageRep:rep];
    return [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
        writeToFile:TXT(file) options:NSDataWritingWithoutOverwriting error:nil];
}
bool lb_find_test(SLICE(text)) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !findField.currentEditor)return false;
    findField.currentEditor.string=TXT(text);
    [surface controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:findField]];
    return true;
}
bool lb_tag_test(SLICE(text)) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !tagField.currentEditor)return false;
    NSTextView *editor=(NSTextView *)tagField.currentEditor;
    editor.string=TXT(text);
    return [surface control:tagField textView:editor doCommandBySelector:@selector(insertNewline:)];
}
bool lb_input_test(SLICE(t),bool accept) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !field)return false;
    NSTextView *editor=(NSTextView *)field.currentEditor;
    if(!editor)return false;
    if(accept) {
        // Exercise AppKit composition without depending on the runner's input source.
        NSRange automatic=NSMakeRange(NSNotFound,0);
        [editor setMarkedText:@"zhong" selectedRange:NSMakeRange(5,0) replacementRange:automatic];
        [editor setMarkedText:@"zhongwen" selectedRange:NSMakeRange(8,0) replacementRange:automatic];
        if(!editor.hasMarkedText ||
           [surface control:field textView:editor doCommandBySelector:@selector(insertNewline:)] ||
           [surface control:field textView:editor doCommandBySelector:@selector(insertTab:)] ||
           [surface control:field textView:editor doCommandBySelector:@selector(cancelOperation:)])return false;
        [editor insertText:TXT(t) replacementRange:automatic];
        if(editor.hasMarkedText || ![editor.string isEqualToString:TXT(t)])return false;
    }
    return [surface control:field textView:(NSTextView *)field.currentEditor doCommandBySelector:accept?@selector(insertNewline:):@selector(cancelOperation:)];
}

#include <time.h>
uint64_t lb_cpu_us(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000 + (uint64_t)t.tv_nsec / 1000;
}
