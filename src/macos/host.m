// AppKit adapter. The application owns the state, hit testing and display list.
// Calls run on the main thread. Never hold a pointer into a Blood buffer.
#import "popover.h"
#import "ai_stream.h"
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
typedef enum : uint8_t {
    CMD_FADE_GROUP = 0,
    CMD_BACKDROP,
    CMD_PLATE,
    CMD_ROUND_CLIP,
    CMD_BOX,
    CMD_CLIP,
    CMD_LINE,
    CMD_TEXT_SHAPED,
    CMD_TEXT_FALLBACK,
    CMD_RICH,
    CMD_FADE,
    CMD_IMAGE,
    CMD_GRID,
    CMD_WATERMARK
} CmdKind;

typedef struct {
    double a, b, c, d, e, f, g, h;
    double p0;
    uint64_t hash;
    uint32_t color;
    uint32_t flags;
    CFTypeRef obj1;
    CFTypeRef obj2;
    CmdKind kind;
    uint8_t shape;
} DrawCmd;

typedef struct {
    DrawCmd *items;
    size_t count;
    size_t cap;
} DrawList;

static DrawList frameList, nextList, previousList;
static void drawListReplay(const DrawList *list, CGContextRef ctx, BOOL toScreen, BOOL isPDF, BOOL interactive);
static void drawListReset(DrawList *list);
static void drawListMove(DrawList *dst, DrawList *src);
static void drawListCopy(DrawList *dst, const DrawList *src);
static NSWindow *window;
static NSPanel *settings;
static NSTextField *field;
static NSTextField *tagField, *findField;
static NSString *confirmedQuery;
static NSScrollView *composer;
static NSString *composerScope;
static NSUInteger draftBytes, draftContentHeight;
static BOOL draftValid;
static CGFloat draftMaxHeight;
static NSUInteger draftHeight(void) {
    NSTextView *input=composer.documentView;
    if(!input.string.length)return 0;
    // Use the same text container and insets as the native editor.
    NSLayoutManager *layout=input.layoutManager;
    [layout ensureLayoutForBoundingRect:NSMakeRect(0,0,NSWidth(composer.frame),draftMaxHeight) inTextContainer:input.textContainer];
    CGFloat bottom=MAX(NSMaxY([layout usedRectForTextContainer:input.textContainer]),NSMaxY(layout.extraLineFragmentRect));
    return (NSUInteger)MIN(draftMaxHeight,ceil(bottom+2*input.textContainerInset.height));
}
static BOOL composingDraft(void) {
    return composer && window.firstResponder==composer.documentView;
}
static NSData *result;
static NSCache *images;
static uint64_t stringResult(NSString *s) {
    result = [s dataUsingEncoding:NSUTF8StringEncoding];
    return result.length;
}
extern NSString *lb_public_version(void);
uint64_t lb_public_version_text(void) {
    return stringResult(lb_public_version() ?: @"");
}
uint64_t lb_app_version(void) {
    NSBundle *app=NSBundle.mainBundle;
    if (![app.bundleIdentifier isEqual:@"app.limbri.blood"]) return 0;
    return stringResult([app objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
}
void lb_copy(uint8_t *dest, size_t n) {
    if (n == result.length && n) memcpy(dest, result.bytes, n);
    result = nil;
}
static void post(Input i) {
    [queue addObject:[NSValue valueWithBytes:&i objCType:@encode(Input)]];
}
// Sparkle can finish on the main run loop while lb_poll is waiting for an event.
void lb_update_changed(void) {
    if (!settings) return;
    post((Input){.kind=20});
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
        location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil
        subtype:0 data1:0 data2:0] atStart:NO];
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
static NSMutableArray<NSArray<NSNumber *> *> *textEdits;
static NSString *priorText;
static NSAttributedString *pendingStyledTitle;
static NSRange selectedText;
static NSInteger selectionEvent = -1;
static NSEvent *pointerEvent;

// The document stores formatting separately. Log UTF-16 replacements only,
// never interrupt marked text or replace the live AppKit field editor.
static void trackEdit(NSString *next) {
    NSString *old=priorText;
    if(!old || !next || [old isEqualToString:next])return;
    NSUInteger a=0,b=old.length,c=next.length;
    while(a<b && a<c && [old characterAtIndex:a]==[next characterAtIndex:a])a++;
    if(a && a<b && CFStringIsSurrogateLowCharacter([old characterAtIndex:a]))a--;
    while(b>a && c>a && [old characterAtIndex:b-1]==[next characterAtIndex:c-1]){b--;c--;}
    if(b<old.length && CFStringIsSurrogateLowCharacter([old characterAtIndex:b])){b++;c++;}
    [textEdits addObject:@[@(a),@(b),@(c-a)]];
    priorText=next.copy;
}
uint64_t lb_text_edits(void) {
    result=[NSJSONSerialization dataWithJSONObject:textEdits ?: @[] options:0 error:nil];
    return result.length;
}
void lb_select_span(uint64_t a,uint64_t b) {
    NSTextView *editor=(NSTextView *)field.currentEditor;
    if(editor && a<b && b<=editor.string.length){
        editor.selectedRange=NSMakeRange(a,b-a);
        [editor scrollRangeToVisible:editor.selectedRange];
    }
}
// Change English case without changing the UTF-16 offsets of adjacent spans.
uint64_t lb_letter_case(SLICE(t),uint64_t a,uint64_t b,uint64_t mode) {
    NSString *s=TXT(t);
    if(!b)b=s.length;
    if(a>=b || b>s.length)return stringResult(s);
    NSMutableString *out=[s mutableCopy];
    BOOL initial=YES;
    for(NSUInteger i=a;i<b;i++){
        unichar ch=[s characterAtIndex:i];
        BOOL upper=mode==0 || (mode==2 && initial);
        if(upper && ch>='a' && ch<='z')ch-=32;
        else if(!upper && ch>='A' && ch<='Z')ch+=32;
        initial=!((ch>='A' && ch<='Z') || (ch>='a' && ch<='z') || ch=='\'');
        if(ch!=[s characterAtIndex:i])[out replaceCharactersInRange:NSMakeRange(i,1) withString:[NSString stringWithCharacters:&ch length:1]];
    }
    return stringResult(out);
}

static void finishEditWithKey(BOOL commit,uint64_t key) {
    if (!field) return;
    NSTextField *f=field; field=nil;
    editValue = [f.currentEditor.string copy] ?: f.stringValue;
    trackEdit(editValue);
    NSString *trimmed=[editValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange trimmedRange=[editValue rangeOfString:trimmed options:NSLiteralSearch];
    NSRange selection=f.currentEditor.selectedRange;
    selectionEvent=-1;
    if(commit && trimmed.length && trimmedRange.location!=NSNotFound){
        NSRange common=NSIntersectionRange(selection,trimmedRange);
        NSEvent *e=pointerEvent ?: NSApp.currentEvent;
        if(common.length && common.length<trimmed.length && e.type==NSEventTypeLeftMouseDown){
            selectedText=NSMakeRange(common.location-trimmedRange.location,common.length);
            selectionEvent=e.eventNumber;
        }
        if(NSMaxRange(trimmedRange)<editValue.length)
            [textEdits addObject:@[@(NSMaxRange(trimmedRange)),@(editValue.length),@0]];
        if(trimmedRange.location)[textEdits addObject:@[@0,@(trimmedRange.location),@0]];
    }
    priorText=nil;
    [f removeFromSuperview];
    [window makeFirstResponder:window.initialFirstResponder];
    post((Input){.kind=commit ? 7 : 8,.key=key});
}
static void finishEdit(BOOL commit) {finishEditWithKey(commit,0);}
// Keep the native title bar independent of the floating canvas controls.
// AppKit positions the buttons even when the content view is flipped.
static void configureTitlebar(NSWindow *w,NSToolbarIdentifier identifier) {
    w.titleVisibility=NSWindowTitleHidden;
    w.titlebarAppearsTransparent=YES;
    w.toolbarStyle=NSWindowToolbarStyleUnified;
    w.titlebarSeparatorStyle=NSTitlebarSeparatorStyleNone;
    w.toolbar=[[NSToolbar alloc] initWithIdentifier:identifier];
}
@interface Surface : NSView <NSWindowDelegate, NSApplicationDelegate, NSTextFieldDelegate>
@property NSInteger tagValue;
@property NSRect leftGutter, rightGutter;
@end
@implementation Surface
- (void)resetCursorRects {
    [super resetCursorRects];
    if(!NSIsEmptyRect(_leftGutter)) [self addCursorRect:_leftGutter cursor:NSCursor.resizeLeftRightCursor];
    if(!NSIsEmptyRect(_rightGutter)) [self addCursorRect:_rightGutter cursor:NSCursor.resizeLeftRightCursor];
}
- (void)pickItem:(NSMenuItem *)item {self.tagValue=item.tag;}
- (BOOL)application:(NSApplication *)app openFile:(NSString *)filename {
    finishEdit(YES);
    if(!documents)documents=[NSMutableArray array];
    [documents addObject:filename];post((Input){.kind=15});return YES;
}
- (BOOL)isFlipped {return YES;}
- (BOOL)acceptsFirstResponder {return YES;}
- (void)drawRect:(NSRect)r {
    NSGraphicsContext *gc=NSGraphicsContext.currentContext;
    if(gc)drawListReplay(settings && self.window==window ? &previousList : &frameList, gc.CGContext, gc.drawingToScreen, NO, YES);
}
- (void)viewDidChangeEffectiveAppearance { post((Input){.kind=1}); }
- (void)windowDidResize:(NSNotification *)n { post((Input){.kind=1}); }
- (void)windowDidResignKey:(NSNotification *)n { if(n.object==window)post((Input){.kind=17}); }
- (BOOL)windowShouldClose:(NSWindow *)sender { if(sender==settings){post((Input){.kind=16});return NO;} finishEdit(YES); post((Input){.kind=9}); return NO; }
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    // Sparkle can request termination from a run-loop callback between input
    // events. Wake lb_poll and let Blood commit text, ask to save and flush.
    [self windowShouldClose:window];
    [sender postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
        location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil
        subtype:0 data1:0 data2:0] atStart:NO];
    return NSTerminateCancel;
}
- (void)mouse:(NSEvent *)e kind:(uint64_t)kind {
    NSPoint p=[self convertPoint:e.locationInWindow fromView:nil];
    if(settings && self.window!=settings)return;
    Input i={.kind=kind,.x=p.x,.y=p.y,.mods=modifiers(e.modifierFlags)};
    if (kind==2) {
        if(composingDraft())[window makeFirstResponder:self];
        i.count=e.clickCount;pointerEvent=e;finishEdit(YES);pointerEvent=nil;
        if(selectionEvent==e.eventNumber && selectionEvent!=-1){i.dx=selectedText.location;i.dy=selectedText.length;}
        selectionEvent=-1;
    }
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
- (void)rightMouseDragged:(NSEvent *)e { [self mouse:e kind:22]; }
- (void)rightMouseUp:(NSEvent *)e { [self mouse:e kind:23]; }
- (void)mouseMoved:(NSEvent *)e { [self mouse:e kind:11]; }
- (void)mouseExited:(NSEvent *)event {post((Input){.kind=21});}
- (void)keyDown:(NSEvent *)e {
    if(!(modifiers(e.modifierFlags)&5) && e.characters.length &&
        [e.characters characterAtIndex:0]>=32 && [e.characters characterAtIndex:0]!=127 &&
        [e.characters characterAtIndex:0]<0xf700){
        typing=e; post((Input){.kind=14,.key=e.keyCode});return;
    }
    action(e.keyCode,modifiers(e.modifierFlags));
}
- (void)draftChanged:(NSNotification *)note {
    // The text and caret are native. Invalidate the Blood layout only when
    // the draft affects its height, placeholder or send state.
    if(note.object!=composer.documentView || !composer.superview)return;
    NSUInteger before=draftBytes;
    draftBytes=[[(NSTextView *)note.object string] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    BOOL wasValid=draftValid;
    draftValid=draftBytes>0 && draftBytes<=16000 &&
        [[(NSTextView *)note.object string] rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet.invertedSet].location!=NSNotFound;
    NSUInteger previous=draftContentHeight;
    draftContentHeight=draftHeight();
    if(wasValid!=draftValid || (!before)!=(!draftBytes) || (before>16000)!=(draftBytes>16000) || previous!=draftContentHeight)
        post((Input){.kind=20});
}
- (void)menuAction:(NSMenuItem *)item {
    if(composingDraft() || tagField.currentEditor || findField.currentEditor){
        NSInteger key=item.tag%256;
        // Move keyboard navigation to the outline while keeping the AI draft.
        if(key==18 && composingDraft() && ![(NSTextView *)composer.documentView hasMarkedText])
            [window makeFirstResponder:self];
        NSString *name=@{@0:@"selectAll:",@7:@"cut:",@8:@"copy:",@9:@"paste:",
            @6:((item.tag/256)&2 ? @"redo:" : @"undo:")}[@(key)];
        if(name){[NSApp sendAction:NSSelectorFromString(name) to:nil from:self];return;}
    }
    finishEdit(YES);action(item.tag%256,item.tag/256);
}
- (BOOL)control:(NSControl *)c textView:(NSTextView *)v doCommandBySelector:(SEL)s {
    // The input context has first refusal. Consume only fallback commands that
    // would otherwise end single-line editing or traverse the key-view loop.
    BOOL form=c==findField || c==tagField;
    BOOL tab=s==@selector(insertTab:) || s==@selector(insertBacktab:);
    if (v.hasMarkedText) return (c==field || form) && v==c.currentEditor &&
        (s==@selector(insertNewline:) || tab);
    // The find and tag buttons are drawn on the canvas, outside the key-view loop.
    if (form && tab) return YES;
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
    // AppKit can reuse the field editor for the next topic.
    if (!field || c!=field || v!=field.currentEditor) return NO;
    // Shift-Tab has no topic action. AppKit's default focus traversal would
    // end the edit and commit the pending topic before the user confirms it.
    if (s==@selector(insertBacktab:)) return YES;
    if (s==@selector(cancelOperation:)) {finishEdit(NO); return YES;}
    if (s==@selector(insertNewline:) || s==@selector(insertTab:)) {
        finishEditWithKey(YES,s==@selector(insertTab:)?48:36);
        return YES;
    }
    return NO;
}
- (void)controlTextDidChange:(NSNotification *)n {
    if(n.object==field)trackEdit(field.currentEditor.string);
    if(n.object==findField){
        NSTextView *editor=(NSTextView *)findField.currentEditor;
        // Cancelling a marked suffix can notify with the original query.
        if(editor.hasMarkedText)return;
        NSString *query=editor.string ?: findField.stringValue;
        if([confirmedQuery isEqualToString:query])return;
        confirmedQuery=[query copy];
        post((Input){.kind=19});
    }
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
        window.title=localized(@"Limbri · 枝序",@"Limbri");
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
        [NSNotificationCenter.defaultCenter addObserverForName:NSTextViewDidChangeSelectionNotification
            object:nil queue:nil usingBlock:^(NSNotification *note){
                NSTextView *editor=(NSTextView *)note.object;
                if(!field || editor!=field.currentEditor || editor.hasMarkedText)return;
                NSRange selection=editor.selectedRange;
                // During uncommitted edits the model still has the old offsets.
                BOOL partial=selection.length && selection.length<editor.string.length && !textEdits.count;
                post((Input){.kind=24,.mods=partial?selection.location:0,.count=partial?selection.length:0});
            }];
        // Keep the preview and native event fixtures at the preferred size,
        // even when the test runner uses a smaller virtual display.
        BOOL smoke=[NSProcessInfo.processInfo.arguments containsObject:@"--smoke"];
        NSRect rect=NSMakeRect(0,0,1200,760);
        if(!smoke) {
            NSSize screen=NSScreen.mainScreen.visibleFrame.size;
            rect.size.width=MIN(screen.width-36,rect.size.width);
            rect.size.height=MIN(screen.height-72,rect.size.height);
        }
        window=[[NSWindow alloc] initWithContentRect:rect styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable|NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
        window.title=localized(@"Limbri · 枝序",@"Limbri");
        configureTitlebar(window,@"LimbriEditor");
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
// Leave marked text to AppKit. Consume repeats even after a fast reply.
static BOOL handleComposerSend(NSEvent *e,NSTextView *input) {
    if(input.hasMarkedText || (e.keyCode!=36 && e.keyCode!=76) || modifiers(e.modifierFlags)!=1)return NO;
    if(!e.isARepeat)post((Input){.kind=26});
    return YES;
}
void lb_poll(Input *out) {
    @autoreleasepool {
        while(!queue.count) {
            @autoreleasepool {
                NSEvent *e=[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:(wakeDate ?: NSDate.distantFuture) inMode:NSDefaultRunLoopMode dequeue:YES];
                if(!e) {
                    if(wakeDate){wakeDate=nil;post((Input){.kind=20});}
                    continue;
                }
                if(e.type==NSEventTypeKeyDown && composingDraft()){
                    NSTextView *input=composer.documentView;
                    if(handleComposerSend(e,input))continue;
                    if(e.keyCode==53 && !input.hasMarkedText){
                        [window makeFirstResponder:surface];
                        post((Input){.kind=26,.key=53});continue;
                    }
                    [NSApp sendEvent:e];[NSApp updateWindows];continue;
                }
                if(e.type==NSEventTypeKeyDown && (e.modifierFlags & NSEventModifierFlagCommand)) {
                    if(!field && !tagField && !findField.currentEditor && (window.isKeyWindow||settings.isKeyWindow)) { [surface keyDown:e]; continue; }
                    if(field || tagField || findField.currentEditor) {
                        NSDictionary *sel=@{@"a":@"selectAll:",@"c":@"copy:",@"x":@"cut:",@"v":@"paste:",@"z":(modifiers(e.modifierFlags)&2?@"redo:":@"undo:")};
                        NSString *name=sel[e.charactersIgnoringModifiers.lowercaseString];
                        if(name) { [NSApp sendAction:NSSelectorFromString(name) to:nil from:nil]; continue; }
                        if(field && modifiers(e.modifierFlags)==1) {
                            NSNumber *style=@{@"b":@0,@"i":@1,@"u":@2}[e.charactersIgnoringModifiers.lowercaseString];
                            NSTextView *editor=(NSTextView *)field.currentEditor;
                            NSRange selection=editor.selectedRange;
                            if(style && selection.length && !editor.hasMarkedText){
                                NSRange title=[editor.string rangeOfString:[editor.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] options:NSLiteralSearch];
                                NSRange range=NSIntersectionRange(selection,title);
                                if(range.length){
                                    BOOL partial=range.length<title.length;
                                    finishEdit(YES);
                                    post((Input){.kind=25,.key=style.unsignedIntegerValue,
                                        .mods=partial?range.location-title.location:0,.count=partial?range.length:0});
                                }
                                continue;
                            }
                        }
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

static inline uint64_t fnv1a(const uint8_t *p, size_t n) {
    uint64_t h=14695981039346656037ULL;
    for(size_t i=0;i<n;i++){h^=p[i];h*=1099511628211ULL;}
    return h;
}
static inline uint64_t doubleBits(double v) {
    uint64_t b=0; memcpy(&b,&v,sizeof(b)); return b;
}

// --- Display list management (flat C buffer, bounded capacity) ---
static void drawListReset(DrawList *list) {
    for(size_t i=0;i<list->count;i++){
        if(list->items[i].obj1)CFRelease(list->items[i].obj1);
        if(list->items[i].obj2)CFRelease(list->items[i].obj2);
    }
    list->count=0;
    if(list->cap>8192){
        free(list->items);
        list->items=NULL;
        list->cap=0;
    }
}
static void drawListReserve(DrawList *list, size_t need) {
    if(need<=list->cap)return;
    size_t cap=list->cap ? list->cap*2 : 256;
    while(cap<need)cap*=2;
    DrawCmd *p=(DrawCmd *)realloc(list->items, cap*sizeof(DrawCmd));
    if(!p)return;
    list->items=p;
    list->cap=cap;
}
static inline DrawCmd *drawListPush(DrawList *list, CmdKind kind) {
    if(list->count>=list->cap)drawListReserve(list, list->count+1);
    if(list->count>=list->cap)return NULL;
    DrawCmd *cmd=&list->items[list->count++];
    memset(cmd,0,sizeof(*cmd));
    cmd->kind=kind;
    return cmd;
}
static void drawListMove(DrawList *dst, DrawList *src) {
    drawListReset(dst);
    DrawCmd *tmpItems=dst->items; size_t tmpCap=dst->cap;
    dst->items=src->items; dst->count=src->count; dst->cap=src->cap;
    src->items=tmpItems; src->count=0; src->cap=tmpCap;
    if(src->cap>8192){free(src->items);src->items=NULL;src->cap=0;}
}
static void drawListCopyRange(DrawList *dst, const DrawList *src, size_t start, size_t count) {
    if(!count)return;
    drawListReserve(dst, dst->count+count);
    if(dst->count+count>dst->cap)return;
    for(size_t i=0;i<count;i++){
        DrawCmd c=src->items[start+i];
        if(c.obj1)CFRetain(c.obj1);
        if(c.obj2)CFRetain(c.obj2);
        dst->items[dst->count++]=c;
    }
}
static void drawListCopy(DrawList *dst, const DrawList *src) {
    drawListReset(dst);
    drawListCopyRange(dst, src, 0, src->count);
}

// --- Bounded sRGB CGColor cache (256 slots) ---
static CGColorSpaceRef srgbSpace(void) {
    static CGColorSpaceRef cs;
    if(!cs)cs=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    return cs;
}
// See color_code in model/format.blood. Bare RGB remains opaque.
static CGFloat paintAlpha(uint32_t c) {
    uint32_t a=c>>24;
    return a==0 ? 1.0 : a==255 ? 0.0 : a/255.0;
}
static NSString *svgOpacity(CGFloat alpha) {
    return alpha>=1 ? @"" : [NSString stringWithFormat:@" opacity='%g'",alpha];
}
static CGColorRef cgColor(uint32_t c) {
    typedef struct { uint32_t key; bool used; CGColorRef cg; } ColorSlot;
    static ColorSlot slots[256];
    uint32_t idx=(c*2654435761u)>>24;
    ColorSlot *s=&slots[idx];
    if(s->used && s->key==c)return s->cg;
    if(s->cg)CGColorRelease(s->cg);
    CGFloat rgba[4]={((c>>16)&255)/255.,((c>>8)&255)/255.,(c&255)/255.,paintAlpha(c)};
    s->cg=CGColorCreate(srgbSpace(), rgba);
    s->key=c; s->used=true;
    return s->cg;
}
static NSColor *ink(uint32_t c) {
    return [NSColor colorWithSRGBRed:((c>>16)&255)/255. green:((c>>8)&255)/255. blue:(c&255)/255. alpha:paintAlpha(c)];
}

// --- Current typeface state (set by lb_typeface, reset to "",0 by caller) ---
enum {
    TF_ITALIC    = 1u,
    TF_UNDERLINE = 2u,
    TF_STRIKE    = 4u,
    TF_LEFT      = 8u,
    TF_RIGHT     = 16u,
};
static char tfFamily[512];
static uint16_t tfPrimaryLen;
static uint16_t tfFamilyLen;
static uint64_t tfFamilyHash;
static uint32_t tfFlags;

void lb_typeface(SLICE(family), uint64_t flags) {
    tfFlags = (uint32_t)(flags & 0xf1fu);
    if (!familyLen || !family) {
        tfPrimaryLen = tfFamilyLen = 0;
        tfFamilyHash = tfFlags>>8;
        return;
    }
    size_t n = familyLen < sizeof(tfFamily) - 1 ? familyLen : sizeof(tfFamily) - 1;
    memcpy(tfFamily, family, n);
    tfFamily[n] = '\0';
    tfPrimaryLen = tfFamilyLen = (uint16_t)n;
    tfFamilyHash = fnv1a((const uint8_t *)tfFamily, n) ^ (tfFlags>>8);
}

// Use both names as a single cache key. Only topic text can opt into
// script-specific runs. Ordinary controls and watermarks use lb_typeface.
void lb_topic_face(SLICE(family), SLICE(cjk), uint64_t flags) {
    lb_typeface(family,familyLen,flags);
    if(!cjkLen || (cjkLen==4 && !memcmp(cjk,"Auto",4)) || cjkLen+1+tfPrimaryLen>sizeof(tfFamily))return;
    tfFamily[tfPrimaryLen]=0;
    memcpy(tfFamily+tfPrimaryLen+1,cjk,cjkLen);
    tfFamilyLen=(uint16_t)(tfPrimaryLen+1+cjkLen);
    tfFamilyHash=fnv1a((const uint8_t *)tfFamily,tfFamilyLen) ^ (tfFlags>>8);
}
static NSString *cjkFamily(void) {
    if(tfFamilyLen<=tfPrimaryLen)return nil;
    return [[NSString alloc] initWithBytes:tfFamily+tfPrimaryLen+1 length:tfFamilyLen-tfPrimaryLen-1 encoding:NSUTF8StringEncoding];
}
static NSFontWeight systemWeight(unsigned code,bool bold) {
    switch(code){
        case 2:return NSFontWeightThin;
        case 3:return NSFontWeightLight;
        case 4:return NSFontWeightRegular;
        case 5:return NSFontWeightMedium;
        case 6:return NSFontWeightSemibold;
        case 7:return NSFontWeightBold;
        case 8:return NSFontWeightHeavy;
        case 9:return NSFontWeightBlack;
        default:return bold ? NSFontWeightSemibold : NSFontWeightRegular;
    }
}
static NSFont *resolveFont(const char *family, size_t length, double size, bool bold, bool italic) {
    NSFont *f = nil;
    if (length > 0) {
        NSString *fam = [[NSString alloc] initWithBytes:family length:length encoding:NSUTF8StringEncoding];
        if (fam.length) {
            NSFontManager *fm = [NSFontManager sharedFontManager];
            NSFontTraitMask traits = (bold ? NSBoldFontMask : 0) | (italic ? NSItalicFontMask : 0);
            static const NSInteger weights[]={0,0,2,3,5,6,8,9,11,13};
            unsigned code=tfFlags>>8;
            NSInteger weight = (code>=2 && code<=9) ? weights[code] : (bold ? 9 : 5);
            f = [fm fontWithFamily:fam traits:traits weight:weight size:size];
            if (!f && traits) {
                if (bold) f = [fm fontWithFamily:fam traits:NSBoldFontMask weight:9 size:size];
                if (!f) f = [fm fontWithFamily:fam traits:0 weight:5 size:size];
                if (f && bold) f = [fm convertFont:f toHaveTrait:NSBoldFontMask] ?: f;
                if (f && italic) f = [fm convertFont:f toHaveTrait:NSItalicFontMask] ?: f;
            }
            if (!f) {
                f = [NSFont fontWithName:fam size:size];
                if (f && bold) f = [fm convertFont:f toHaveTrait:NSBoldFontMask] ?: f;
                if (f && italic) f = [fm convertFont:f toHaveTrait:NSItalicFontMask] ?: f;
            }
        }
    }
    if (!f) {
        f = [NSFont systemFontOfSize:size weight:systemWeight(tfFlags>>8,bold)];
        if (italic) {
            NSFont *it = [[NSFontManager sharedFontManager] convertFont:f toHaveTrait:NSItalicFontMask];
            if (it) f = it;
        }
    }
    if (italic && !([[NSFontManager sharedFontManager] traitsOfFont:f] & NSItalicFontMask)) {
        CGAffineTransform oblique = CGAffineTransformMake(1.0, 0.0, 0.21, 1.0, 0.0, 0.0);
        CTFontRef slanted = CTFontCreateCopyWithAttributes((__bridge CTFontRef)f, size, &oblique, NULL);
        if (slanted) f = CFBridgingRelease(slanted);
    }
    return f;
}

static NSArray<NSTextCheckingResult *> *cjkRuns(NSString *s) {
    static NSRegularExpression *pattern;
    if(!pattern)pattern=[NSRegularExpression regularExpressionWithPattern:
        @"[\\p{Han}\\p{Hiragana}\\p{Katakana}\\p{Hangul}\\p{Bopomofo}\\u3000-\\u303F\\uFF01-\\uFFEF]+"
        options:0 error:nil];
    return [pattern matchesInString:s options:0 range:NSMakeRange(0,s.length)];
}
static NSAttributedString *styledText(NSString *s,NSDictionary *attrs,double size,bool bold) {
    if(tfFamilyLen<=tfPrimaryLen)return [[NSAttributedString alloc] initWithString:s attributes:attrs];
    NSMutableAttributedString *text=[[NSMutableAttributedString alloc] initWithString:s attributes:attrs];
    NSArray<NSTextCheckingResult *> *runs=cjkRuns(s);
    if(runs.count){
        NSFont *face=resolveFont(tfFamily+tfPrimaryLen+1,tfFamilyLen-tfPrimaryLen-1,size,bold,(tfFlags&TF_ITALIC)!=0);
        for(NSTextCheckingResult *run in runs)
            [text addAttribute:NSFontAttributeName value:face range:[s rangeOfComposedCharacterSequencesForRange:run.range]];
    }
    return text;
}

// --- Bounded font + metrics cache (64 slots) ---
typedef struct {
    uint64_t sizeBits;
    uint64_t familyHash;
    uint16_t familyLen;
    char family[sizeof(tfFamily)];
    bool bold;
    bool italic;
    bool used;
    CFTypeRef font;
    CFTypeRef ctAttrs;
    double ascenderCeil;
    double lineHeight;
    double underlineOffset;
    double strikeOffset;
    double lineThickness;
} FontEntry;
static FontEntry fontCache[64];
static const FontEntry *cachedFont(double size, bool bold) {
    bool italic = (tfFlags & TF_ITALIC) != 0;
    uint64_t bits=doubleBits(size);
    uint64_t h=(bits ^ (bold ? 0x9e3779b97f4a7c15ULL : 0ULL) ^
                (italic ? 0xbf58476d1ce4e5b9ULL : 0ULL) ^
                (tfFamilyHash * 0x94d049bb133111ebULL))*11400714819323198485ULL;
    FontEntry *e=&fontCache[h>>58];
    if(e->used && e->sizeBits==bits && e->bold==bold && e->italic==italic &&
       e->familyHash==tfFamilyHash && e->familyLen==tfFamilyLen &&
       (!tfFamilyLen || !memcmp(e->family,tfFamily,tfFamilyLen)))
        return e;
    if(e->font)CFRelease(e->font);
    if(e->ctAttrs)CFRelease(e->ctAttrs);
    NSFont *f=resolveFont(tfFamily,tfPrimaryLen,size,bold,italic);
    NSDictionary *attrs=@{
        NSFontAttributeName:f,
        (__bridge NSString *)kCTForegroundColorFromContextAttributeName:@YES
    };
    e->sizeBits=bits;
    e->familyHash=tfFamilyHash;
    e->familyLen=tfFamilyLen;
    if(tfFamilyLen)memcpy(e->family,tfFamily,tfFamilyLen);
    e->bold=bold;
    e->italic=italic;
    e->used=true;
    e->font=CFBridgingRetain(f);
    e->ctAttrs=CFBridgingRetain(attrs);
    e->ascenderCeil=ceil(f.ascender);
    e->lineHeight=ceil(f.ascender-f.descender+f.leading)+2;
    e->underlineOffset=MAX(1.0, f.underlinePosition < 0 ? -f.underlinePosition : size * 0.14);
    e->strikeOffset=(f.xHeight > size * 0.2) ? (f.xHeight * 0.52) : (f.ascender * 0.36);
    e->lineThickness=MAX(1.0, f.underlineThickness > 0 ? f.underlineThickness : size * 0.06);
    return e;
}
static NSFont *font(double size,bool bold) {
    return (__bridge NSFont *)cachedFont(size,bold)->font;
}

// --- Bounded 2-way LRU shaped-line cache (2048 entries) ---
typedef struct {
    uint64_t hash;
    uint64_t sizeBits;
    uint64_t familyHash;
    uint64_t stamp;
    char *bytes;
    char *family;
    uint16_t len;
    uint16_t familyLen;
    bool bold;
    bool italic;
    CTLineRef line;
    double width;
} ShapedEntry;
#define SHAPED_SETS 1024
static ShapedEntry shapedCache[SHAPED_SETS][2];
static uint64_t shapedClock;

static inline bool hasControlUTF8(const uint8_t *t, size_t len) {
    for(size_t i=0;i<len;i++){
        uint8_t b=t[i];
        if(b<0x20 || b==0x7f)return true;
        if(b==0xc2 && i+1<len && (t[i+1]&0xe0)==0x80)return true;
    }
    return false;
}
static CTLineRef shapedLineFast(const uint8_t *t, size_t len, double size, bool bold, const FontEntry *fe, double *outWidth) {
    if(!len || len>256 || hasControlUTF8(t,len))return NULL;
    bool italic = (tfFlags & TF_ITALIC) != 0;
    uint64_t bits=doubleBits(size);
    uint64_t h=fnv1a(t,len) ^ (bits*0x9e3779b97f4a7c15ULL) ^
        (bold?0x517cc1b727220a95ULL:0ULL) ^
        (italic?0xbf58476d1ce4e5b9ULL:0ULL) ^
        (tfFamilyHash*0x94d049bb133111ebULL);
    size_t set=(size_t)(h & (SHAPED_SETS-1));
    ShapedEntry *way=shapedCache[set];
    for(int w=0;w<2;w++){
        ShapedEntry *e=&way[w];
        if(e->line && e->hash==h && e->len==len && e->sizeBits==bits &&
           e->bold==bold && e->italic==italic &&
           e->familyHash==tfFamilyHash && e->familyLen==tfFamilyLen &&
           (!tfFamilyLen || (e->family && !memcmp(e->family,tfFamily,tfFamilyLen))) &&
           !memcmp(e->bytes,t,len)){
            e->stamp=++shapedClock;
            *outWidth=e->width;
            return e->line;
        }
    }
    NSString *s=[[NSString alloc] initWithBytes:t length:len encoding:NSUTF8StringEncoding];
    if(!s.length)return NULL;
    NSAttributedString *text=styledText(s,(__bridge NSDictionary *)fe->ctAttrs,size,bold);
    CTLineRef line=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    if(!line)return NULL;
    double width=CTLineGetTypographicBounds(line,NULL,NULL,NULL);
    ShapedEntry *slot=(!way[0].line || (way[1].line && way[0].stamp<way[1].stamp)) ? &way[0] : &way[1];
    if(slot->line)CFRelease(slot->line);
    slot->line=NULL;
    free(slot->bytes); slot->bytes=NULL;
    free(slot->family); slot->family=NULL;
    char *bCopy=(char *)malloc(len);
    char *fCopy=tfFamilyLen ? (char *)malloc(tfFamilyLen) : NULL;
    if(bCopy && (!tfFamilyLen || fCopy)){
        memcpy(bCopy,t,len);
        if(fCopy)memcpy(fCopy,tfFamily,tfFamilyLen);
        slot->bytes=bCopy; slot->family=fCopy;
        slot->hash=h; slot->sizeBits=bits; slot->familyHash=tfFamilyHash;
        slot->len=(uint16_t)len; slot->familyLen=tfFamilyLen;
        slot->bold=bold; slot->italic=italic;
        slot->line=line; slot->width=width; slot->stamp=++shapedClock;
        *outWidth=width;
        return line;
    }
    free(bCopy); free(fCopy);
    CFRelease(line);
    return NULL;
}

// --- Bounded 2-way LRU measure cache (512 entries) ---
typedef struct {
    uint64_t hash;
    uint64_t sizeBits;
    uint64_t familyHash;
    uint64_t stamp;
    char *bytes;
    char *family;
    uint16_t len;
    uint16_t familyLen;
    bool bold;
    bool italic;
    bool used;
    double width;
} MeasureEntry;
#define MEASURE_SETS 256
static MeasureEntry measureCache[MEASURE_SETS][2];
static uint64_t measureClock;

// --- Bounded rasterized 9-slice plate shadow cache (32 entries) ---
typedef struct {
    uint32_t color;
    uint8_t scale;
    bool used;
    double radius, blur, opacity;
    CGFloat pad, cap;
    uint64_t stamp;
    CGImageRef full;
    CGImageRef slices[9];
} PlateEntry;
#define PLATE_SLOTS 32
static PlateEntry plateCache[PLATE_SLOTS];
static uint64_t plateClock;

static const PlateEntry *cachedPlate(uint32_t c, double radius, double blur, double opacity, uint8_t scale) {
    for(int i=0;i<PLATE_SLOTS;i++){
        PlateEntry *e=&plateCache[i];
        if(e->used && e->color==c && e->scale==scale && e->radius==radius && e->blur==blur && e->opacity==opacity){
            e->stamp=++plateClock;
            return e;
        }
    }
    PlateEntry *slot=&plateCache[0];
    for(int i=0;i<PLATE_SLOTS;i++){
        if(!plateCache[i].used){slot=&plateCache[i];break;}
        if(plateCache[i].stamp<slot->stamp)slot=&plateCache[i];
    }
    if(slot->used){
        if(slot->full)CGImageRelease(slot->full);
        for(int k=0;k<9;k++)if(slot->slices[k])CGImageRelease(slot->slices[k]);
        memset(slot,0,sizeof(*slot));
    }
    CGFloat pad=ceil(blur*1.5)+2, cap=pad+radius;
    CGFloat dim=cap*2+4;
    size_t px=(size_t)ceil(dim*scale);
    if(px<4 || px>2048)return NULL;
    CGContextRef bctx=CGBitmapContextCreate(NULL,px,px,8,0,srgbSpace(),(CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if(!bctx)return NULL;
    CGContextTranslateCTM(bctx,0,px);
    CGContextScaleCTM(bctx,scale,-scale);
    NSGraphicsContext *prevGC=NSGraphicsContext.currentContext;
    NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:bctx flipped:YES];
    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow=[NSShadow new];
    shadow.shadowColor=[NSColor colorWithWhite:0 alpha:opacity];
    shadow.shadowBlurRadius=blur;
    shadow.shadowOffset=NSMakeSize(0,-2);
    [shadow set];
    [ink(c) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(pad,pad,dim-2*pad,dim-2*pad) xRadius:radius yRadius:radius] fill];
    [NSGraphicsContext restoreGraphicsState];
    NSGraphicsContext.currentContext=prevGC;
    CGImageRef full=CGBitmapContextCreateImage(bctx);
    CGContextRelease(bctx);
    if(!full)return NULL;
    CGFloat cPx=cap*scale;
    CGFloat midPx=px-2*cPx;
    if(midPx<1)midPx=1;
    // CGImageCreateWithImageInRect uses top-down pixel coordinates (0 = visual top).
    CGRect rects[9]={
        CGRectMake(0,         0,         cPx,   cPx),
        CGRectMake(cPx,       0,         midPx, cPx),
        CGRectMake(px-cPx,    0,         cPx,   cPx),
        CGRectMake(0,         cPx,       cPx,   midPx),
        CGRectMake(cPx,       cPx,       midPx, midPx),
        CGRectMake(px-cPx,    cPx,       cPx,   midPx),
        CGRectMake(0,         px-cPx,    cPx,   cPx),
        CGRectMake(cPx,       px-cPx,    midPx, cPx),
        CGRectMake(px-cPx,    px-cPx,    cPx,   cPx)
    };
    slot->color=c; slot->scale=scale; slot->radius=radius; slot->blur=blur; slot->opacity=opacity;
    slot->pad=pad; slot->cap=cap; slot->full=full; slot->used=true; slot->stamp=++plateClock;
    for(int k=0;k<9;k++)slot->slices[k]=CGImageCreateWithImageInRect(full,rects[k]);
    return slot;
}

// --- Bounded asset image cache (128 slots) ---
typedef struct {
    uint64_t hash;
    char *bytes;
    uint16_t len;
    CFTypeRef nsImage;
    double w, h;
    uint64_t stamp;
} AssetImageEntry;
#define ASSET_SETS 64
static AssetImageEntry assetImageCache[ASSET_SETS][2];
static uint64_t assetImageClock;

// --- Bounded decoded base64 data-image cache (64 slots, 16 MB cap) ---
typedef struct {
    uint64_t hash;
    size_t len;
    uint8_t *bytes;
    CGImageRef cgImage;
    double w, h;
    size_t bytesCost;
    uint64_t stamp;
} DataImageEntry;
#define DATA_IMG_SETS 32
static DataImageEntry dataImageCache[DATA_IMG_SETS][2];
static uint64_t dataImageClock;
static size_t dataImageBytes;

// --- Bounded tinted icon CGImage cache (256 slots, 4 MB cap) ---
typedef struct {
    uint64_t keyHash;
    uint32_t color;
    uint16_t pxW, pxH;
    CGImageRef cgImage;
    size_t bytesCost;
    uint64_t stamp;
} TintedIconEntry;
#define TINT_SETS 128
static TintedIconEntry tintedCache[TINT_SETS][2];
static uint64_t tintedClock;
static size_t tintedBytes;

static CGImageRef cachedTintedIcon(NSImage *im, uint64_t nameHash, uint32_t color, uint16_t pxW, uint16_t pxH) {
    if(!pxW || !pxH || pxW>1024 || pxH>1024)return NULL;
    uint64_t h=nameHash ^ ((uint64_t)color*0x9e3779b97f4a7c15ULL) ^ (((uint64_t)pxW<<16) | pxH);
    size_t set=(size_t)(h & (TINT_SETS-1));
    TintedIconEntry *way=tintedCache[set];
    for(int w=0;w<2;w++){
        TintedIconEntry *e=&way[w];
        if(e->cgImage && e->keyHash==nameHash && e->color==color && e->pxW==pxW && e->pxH==pxH){
            e->stamp=++tintedClock;
            return e->cgImage;
        }
    }
    size_t cost=(size_t)pxW*(size_t)pxH*4;
    if(tintedBytes+cost > 4*1024*1024){
        for(size_t s=0;s<TINT_SETS;s++){
            for(int w=0;w<2;w++){
                if(tintedCache[s][w].cgImage){
                    CGImageRelease(tintedCache[s][w].cgImage);
                    tintedCache[s][w].cgImage=NULL;
                    tintedCache[s][w].bytesCost=0;
                }
            }
        }
        tintedBytes=0;
    }
    CGContextRef bctx=CGBitmapContextCreate(NULL,pxW,pxH,8,0,srgbSpace(),(CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    if(!bctx)return NULL;
    CGContextTranslateCTM(bctx,0,pxH);
    CGContextScaleCTM(bctx,1,-1);
    NSGraphicsContext *prevGC=NSGraphicsContext.currentContext;
    NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:bctx flipped:YES];
    [im drawInRect:NSMakeRect(0,0,pxW,pxH) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    NSGraphicsContext.currentContext=prevGC;
    // Template colours are RGB. UINT32_MAX keeps the original artwork.
    if (color!=UINT32_MAX) {
        CGContextSetBlendMode(bctx,kCGBlendModeSourceIn);
        CGContextSetFillColorWithColor(bctx,cgColor(color));
        CGContextFillRect(bctx,CGRectMake(0,0,pxW,pxH));
    }
    CGImageRef cg=CGBitmapContextCreateImage(bctx);
    CGContextRelease(bctx);
    if(!cg)return NULL;
    TintedIconEntry *slot=(!way[0].cgImage || (way[1].cgImage && way[0].stamp<way[1].stamp)) ? &way[0] : &way[1];
    if(slot->cgImage){CGImageRelease(slot->cgImage);tintedBytes-=slot->bytesCost;}
    slot->keyHash=nameHash; slot->color=color; slot->pxW=pxW; slot->pxH=pxH;
    slot->cgImage=cg; slot->bytesCost=cost; slot->stamp=++tintedClock;
    tintedBytes+=cost;
    return cg;
}

// --- Bounded linear fade gradient cache (16 slots) ---
static CGGradientRef cachedFadeGradient(uint32_t c) {
    typedef struct { uint32_t color; bool used; CGGradientRef grad; } FadeSlot;
    static FadeSlot slots[16];
    uint32_t idx=(c*2654435761u)>>28;
    FadeSlot *s=&slots[idx];
    if(s->used && s->color==c)return s->grad;
    if(s->grad)CGGradientRelease(s->grad);
    CGFloat r=((c>>16)&255)/255., g=((c>>8)&255)/255., b=(c&255)/255., a=paintAlpha(c);
    CGFloat comps[8]={r,g,b,a, r,g,b,0.};
    CGFloat locs[2]={0.,1.};
    s->grad=CGGradientCreateWithColorComponents(srgbSpace(),comps,locs,2);
    s->color=c; s->used=true;
    return s->grad;
}

static CTLineRef cachedWatermarkLine(const uint8_t *t, size_t len, double fontSize, bool bold, double *outW, double *outAsc, double *outDesc) {
    static uint64_t cacheHash;
    static uint64_t cacheSizeBits;
    static NSFont *cachedFace;
    static size_t cacheLen;
    static uint8_t *cacheBytes;
    static CTLineRef cacheLine;
    static double cacheW, cacheAsc, cacheDesc;

    uint64_t h=fnv1a(t,len);
    uint64_t sBits=doubleBits(fontSize);
    NSFont *f=font(fontSize,bold);
    if(cachedFace==f && cacheLine && cacheHash==h && cacheSizeBits==sBits && cacheLen==len && !memcmp(cacheBytes,t,len)){
        *outW=cacheW; *outAsc=cacheAsc; *outDesc=cacheDesc;
        return cacheLine;
    }
    NSString *raw=[[NSString alloc] initWithBytes:t length:len encoding:NSUTF8StringEncoding];
    if(!raw.length)return NULL;
    NSString *clean=[[raw componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@" "];
    if(!clean.length)return NULL;

    NSDictionary *attrs=@{
        NSFontAttributeName:f,
        (__bridge NSString *)kCTForegroundColorFromContextAttributeName:@YES
    };
    NSAttributedString *as=[[NSAttributedString alloc] initWithString:clean attributes:attrs];
    CTLineRef line=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
    if(!line)return NULL;
    CGFloat asc=0, desc=0, lead=0;
    double w=CTLineGetTypographicBounds(line,&asc,&desc,&lead);
    if(!(w>0)){CFRelease(line);return NULL;}

    uint8_t *copy=(uint8_t *)malloc(len);
    if(!copy){CFRelease(line);return NULL;}
    memcpy(copy,t,len);
    cachedFace=f;
    if(cacheLine)CFRelease(cacheLine);
    free(cacheBytes);
    cacheBytes=copy; cacheHash=h; cacheSizeBits=sBits; cacheLen=len;
    cacheLine=line; cacheW=w; cacheAsc=asc; cacheDesc=desc;
    *outW=w; *outAsc=asc; *outDesc=desc;
    return cacheLine;
}

static inline void watermarkSpacing(double textW, double textH, double zoom, uint32_t density, double *outTileW, double *outTileH) {
    double gapX, minW, gapY, minH;
    if(density==0u){
        gapX=MAX(140.0*zoom, textW*0.85);
        minW=260.0*zoom;
        gapY=140.0*zoom;
        minH=180.0*zoom;
    }else if(density==2u){
        gapX=MAX(48.0*zoom, textW*0.35);
        minW=120.0*zoom;
        gapY=48.0*zoom;
        minH=76.0*zoom;
    }else{
        gapX=MAX(84.0*zoom, textW*0.55);
        minW=180.0*zoom;
        gapY=88.0*zoom;
        minH=120.0*zoom;
    }
    *outTileW=MAX(textW+gapX, minW);
    *outTileH=MAX(textH+gapY, minH);
}

static inline void addRoundedRect(CGContextRef ctx, double x, double y, double w, double h, double r) {
    if(w<=0 || h<=0)return;
    double maxR=MIN(w,h)*0.5;
    if(r>maxR)r=maxR;
    if(r<=0){CGContextAddRect(ctx,CGRectMake(x,y,w,h));return;}
    double x1=x+w, y1=y+h;
    CGContextMoveToPoint(ctx,x+r,y);
    CGContextAddLineToPoint(ctx,x1-r,y);
    CGContextAddArcToPoint(ctx,x1,y,x1,y+r,r);
    CGContextAddLineToPoint(ctx,x1,y1-r);
    CGContextAddArcToPoint(ctx,x1,y1,x1-r,y1,r);
    CGContextAddLineToPoint(ctx,x+r,y1);
    CGContextAddArcToPoint(ctx,x,y1,x,y1-r,r);
    CGContextAddLineToPoint(ctx,x,y+r);
    CGContextAddArcToPoint(ctx,x,y,x+r,y,r);
    CGContextClosePath(ctx);
}

// Menu order matches topic_shapes. The same normalized polygons serve the
// inspector icons, on-screen and print drawing, and the SVG writer.
enum { ShapeEllipse=4, ShapeDiamond, ShapeHexagon, ShapeParallelogram, ShapeTrapezoid, ShapeOctagon, ShapeCount };
static size_t topicVertices(uint64_t shape, CGRect r, CGPoint points[8]) {
    static const struct { size_t count; CGPoint vertices[8]; } polygons[ShapeCount]={
        [ShapeDiamond]={4,{{0.5,0},{1,0.5},{0.5,1},{0,0.5}}},
        [ShapeHexagon]={6,{{0.15,0},{0.85,0},{1,0.5},{0.85,1},{0.15,1},{0,0.5}}},
        [ShapeParallelogram]={4,{{0.15,0},{1,0},{0.85,1},{0,1}}},
        [ShapeTrapezoid]={4,{{0.15,0},{0.85,0},{1,1},{0,1}}},
        [ShapeOctagon]={8,{{0.15,0},{0.85,0},{1,0.25},{1,0.75},{0.85,1},{0.15,1},{0,0.75},{0,0.25}}}
    };
    if(shape>=ShapeCount)return 0;
    size_t n=polygons[shape].count;
    for(size_t i=0;i<n;i++){
        CGPoint v=polygons[shape].vertices[i];
        points[i]=CGPointMake(r.origin.x+v.x*r.size.width,r.origin.y+v.y*r.size.height);
    }
    return n;
}
static void addTopicPath(CGContextRef ctx,uint64_t shape,CGRect r) {
    if(shape==ShapeEllipse){CGContextAddEllipseInRect(ctx,r);return;}
    CGPoint points[8];
    size_t n=topicVertices(shape,r,points);
    if(!n)return;
    CGContextAddLines(ctx,points,n);
    CGContextClosePath(ctx);
}

static inline void drawImageUprightInFlipped(CGContextRef ctx, double x, double y, double w, double h, CGImageRef img) {
    if(!img || w<=0 || h<=0)return;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx,x,y+h);
    CGContextScaleCTM(ctx,1,-1);
    CGContextDrawImage(ctx,CGRectMake(0,0,w,h),img);
    CGContextRestoreGState(ctx);
}

// Share dash lengths across the display list, PDF, SVG and branch menus.
// Value 3 remains the fixed dash for annotations and drag previews.
static size_t branchDash(uint64_t pattern, CGFloat width, CGFloat dash[4]) {
    if(!pattern)return 0;
    if(pattern==3){dash[0]=5;dash[1]=4;return 2;}
    dash[0]=pattern==2 ? 0.1 : (pattern==5 ? 6 : 3)*width;
    dash[1]=2.5*width;
    if(pattern!=4)return 2;
    dash[2]=0.1;dash[3]=dash[1];
    return 4;
}

static bool monotoneAxis(double a,double b,double c,double d) {
    return (a<=b && b<=c && c<=d) || (a>=b && b>=c && c>=d);
}

// Long solid branches fan out from one visible parent to many offscreen
// children. Subdivide only the visible part. The control points stay inside
// the endpoint box, so each monotone half can be culled independently.
static void addBranchCurve(CGContextRef ctx, CGRect clip, CGPoint a, CGPoint b, CGPoint c, CGPoint d, int depth) {
    if((a.x<CGRectGetMinX(clip) && d.x<CGRectGetMinX(clip)) ||
       (a.x>CGRectGetMaxX(clip) && d.x>CGRectGetMaxX(clip)) ||
       (a.y<CGRectGetMinY(clip) && d.y<CGRectGetMinY(clip)) ||
       (a.y>CGRectGetMaxY(clip) && d.y>CGRectGetMaxY(clip))){
        CGContextMoveToPoint(ctx,d.x,d.y);
        return;
    }
    // Replace a segment with its chord only within 0.1 pt of both controls.
    double x=d.x-a.x, y=d.y-a.y;
    double dist=fmax(fabs(x*(b.y-a.y)-y*(b.x-a.x)),fabs(x*(c.y-a.y)-y*(c.x-a.x)));
    if(dist*dist<=0.01*(x*x+y*y)){
        CGContextAddLineToPoint(ctx,d.x,d.y);
        return;
    }
    if(!depth){
        CGContextAddCurveToPoint(ctx,b.x,b.y,c.x,c.y,d.x,d.y);
        return;
    }
    CGPoint mid={(a.x+3*b.x+3*c.x+d.x)/8,(a.y+3*b.y+3*c.y+d.y)/8};
    addBranchCurve(ctx,clip,a,CGPointMake((a.x+b.x)/2,(a.y+b.y)/2),
                   CGPointMake((a.x+2*b.x+c.x)/4,(a.y+2*b.y+c.y)/4),mid,depth-1);
    addBranchCurve(ctx,clip,mid,CGPointMake((b.x+2*c.x+d.x)/4,(b.y+2*c.y+d.y)/4),
                   CGPointMake((c.x+d.x)/2,(c.y+d.y)/2),d,depth-1);
}

static void drawListReplay(const DrawList *list, CGContextRef ctx, BOOL toScreen, BOOL isPDF, BOOL interactive) {
    if(!list || !list->count || !ctx)return;
    // A layer-backed view can have an identity CTM on a Retina display.
    // Device conversion includes the backing transform and works offscreen too.
    CGSize unit=CGContextConvertSizeToDeviceSpace(ctx,CGSizeMake(1,0));
    uint8_t backingScale=hypot(unit.width,unit.height)>1.25 ? 2 : 1;
    BOOL reduceTransparency=toScreen ? NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency : YES;
    uint32_t lastFill=0, lastStroke=0;
    double lastLineWidth=-1.0;
    bool hasFill=false, hasStroke=false, hasRoundCap=false;
    bool textMatrixDirty=false;
    CGAffineTransform savedTextMatrix=CGAffineTransformIdentity;
    size_t n=list->count;
    const DrawCmd *items=list->items;

    for(size_t i=0;i<n;i++){
        const DrawCmd *cmd=&items[i];
        if(textMatrixDirty && cmd->kind!=CMD_TEXT_SHAPED){
            CGContextSetTextMatrix(ctx,savedTextMatrix);
            textMatrixDirty=false;
        }
        switch(cmd->kind){
            case CMD_FADE_GROUP:
                if(cmd->flags){
                    CGContextSaveGState(ctx);
                    CGContextSetAlpha(ctx,cmd->a);
                }else{
                    CGContextRestoreGState(ctx);
                }
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;

            case CMD_BACKDROP: {
                BOOL translucent=toScreen && !reduceTransparency;
                uint32_t c=cmd->color;
                uint32_t fillColor=translucent ? ((c&0xffffff) | ((uint32_t)lround(0.48*255.0)<<24)) : (c&0xffffff);
                CGContextSaveGState(ctx);
                CGContextSetBlendMode(ctx,kCGBlendModeCopy);
                CGContextSetFillColorWithColor(ctx,cgColor(fillColor));
                CGContextFillRect(ctx,CGRectMake(0,0,cmd->a,cmd->b));
                CGContextRestoreGState(ctx);
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;
            }

            case CMD_PLATE: {
                double x=cmd->a, y=cmd->b, w=cmd->c, h=cmd->d;
                double radius=cmd->e, blur=cmd->f, opacity=cmd->g;
                uint32_t c=cmd->color;
                const PlateEntry *pe=cachedPlate(c,radius,blur,opacity,isPDF ? 2 : backingScale);
                if(!pe)break;
                double pad=pe->pad, cap=pe->cap;
                double dx=x-pad, dy=y-pad, dw=w+2*pad, dh=h+2*pad;
                BOOL flat=w>240 && h>240 && !(c>>24);
                double midW=dw-2*cap, midH=dh-2*cap;
                if(midW<0 || midH<0){
                    drawImageUprightInFlipped(ctx,dx,dy,dw,dh,pe->full);
                    break;
                }
                if(flat){
                    if(!hasFill || lastFill!=c){CGContextSetFillColorWithColor(ctx,cgColor(c));lastFill=c;hasFill=true;}
                    CGContextFillRect(ctx,CGRectMake(dx+cap,dy+cap,midW,midH));
                }
                CGContextSaveGState(ctx);
                CGContextTranslateCTM(ctx,dx,dy+dh);
                CGContextScaleCTM(ctx,1,-1);
                // In local unflipped coords: y=dh-cap is visual top, y=0 is visual bottom.
                CGContextDrawImage(ctx,CGRectMake(0,        dh-cap, cap,  cap),  pe->slices[0]);
                CGContextDrawImage(ctx,CGRectMake(cap,      dh-cap, midW, cap),  pe->slices[1]);
                CGContextDrawImage(ctx,CGRectMake(dw-cap,   dh-cap, cap,  cap),  pe->slices[2]);
                CGContextDrawImage(ctx,CGRectMake(0,        cap,    cap,  midH), pe->slices[3]);
                if(!flat)
                    CGContextDrawImage(ctx,CGRectMake(cap,  cap,    midW, midH), pe->slices[4]);
                CGContextDrawImage(ctx,CGRectMake(dw-cap,   cap,    cap,  midH), pe->slices[5]);
                CGContextDrawImage(ctx,CGRectMake(0,        0,      cap,  cap),  pe->slices[6]);
                CGContextDrawImage(ctx,CGRectMake(cap,      0,      midW, cap),  pe->slices[7]);
                CGContextDrawImage(ctx,CGRectMake(dw-cap,   0,      cap,  cap),  pe->slices[8]);
                CGContextRestoreGState(ctx);
                break;
            }

            case CMD_ROUND_CLIP:
                CGContextSaveGState(ctx);
                CGContextBeginPath(ctx);
                addRoundedRect(ctx,cmd->a,cmd->b,cmd->c,cmd->d,cmd->e);
                CGContextClip(ctx);
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;

            case CMD_CLIP:
                if(cmd->c>0){
                    CGContextSaveGState(ctx);
                    CGContextClipToRect(ctx,CGRectMake(cmd->a,cmd->b,cmd->c,cmd->d));
                }else{
                    CGContextRestoreGState(ctx);
                }
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;

            case CMD_BOX: {
                double x=cmd->a, y=cmd->b, w=cmd->c, h=cmd->d, r=cmd->e, stroke=cmd->f;
                uint32_t c=cmd->color;
                if(stroke>0){
                    if(cmd->flags){
                        if(!hasRoundCap){CGContextSetLineCap(ctx,kCGLineCapRound);hasRoundCap=true;}
                        CGFloat pat[2]={cmd->flags==2 ? 0.1 : stroke*3, stroke*2.5};
                        CGContextSetLineDash(ctx,0,pat,2);
                    }
                    if(!hasStroke || lastStroke!=c){CGContextSetStrokeColorWithColor(ctx,cgColor(c));lastStroke=c;hasStroke=true;}
                    if(lastLineWidth!=stroke){CGContextSetLineWidth(ctx,stroke);lastLineWidth=stroke;}
                    if(cmd->shape){
                        CGContextBeginPath(ctx);
                        addTopicPath(ctx,cmd->shape,CGRectMake(x,y,w,h));
                        CGContextSetLineJoin(ctx,kCGLineJoinRound);
                        CGContextStrokePath(ctx);
                        CGContextSetLineJoin(ctx,kCGLineJoinMiter);
                    }else if(r<=0){
                        CGContextStrokeRect(ctx,CGRectMake(x,y,w,h));
                    }else{
                        CGContextBeginPath(ctx);
                        addRoundedRect(ctx,x,y,w,h,r);
                        CGContextStrokePath(ctx);
                    }
                    if(cmd->flags)CGContextSetLineDash(ctx,0,NULL,0);
                }else{
                    if(!hasFill || lastFill!=c){CGContextSetFillColorWithColor(ctx,cgColor(c));lastFill=c;hasFill=true;}
                    if(cmd->shape){
                        CGContextBeginPath(ctx);
                        addTopicPath(ctx,cmd->shape,CGRectMake(x,y,w,h));
                        CGContextFillPath(ctx);
                    }else if(r<=0){
                        CGContextFillRect(ctx,CGRectMake(x,y,w,h));
                    }else{
                        CGContextBeginPath(ctx);
                        addRoundedRect(ctx,x,y,w,h,r);
                        CGContextFillPath(ctx);
                    }
                }
                break;
            }

            case CMD_LINE: {
                double width=cmd->p0;
                uint32_t c=cmd->color;
                uint32_t dash=cmd->flags;
                if(!hasStroke || lastStroke!=c){CGContextSetStrokeColorWithColor(ctx,cgColor(c));lastStroke=c;hasStroke=true;}
                if(lastLineWidth!=width){CGContextSetLineWidth(ctx,width);lastLineWidth=width;}
                if(!hasRoundCap){CGContextSetLineCap(ctx,kCGLineCapRound);hasRoundCap=true;}
                if(dash){
                    CGFloat pat[4];
                    size_t count=branchDash(dash,width,pat);
                    CGContextSetLineDash(ctx,0,pat,count);
                }
                CGContextBeginPath(ctx);
                CGContextMoveToPoint(ctx,cmd->a,cmd->b);
                if(cmd->c==cmd->a && cmd->d==cmd->b && cmd->e==cmd->g && cmd->f==cmd->h){
                    CGContextAddLineToPoint(ctx,cmd->g,cmd->h);
                }else if(interactive && !dash &&
                         (fabs(cmd->b-cmd->h)>1024 || fabs(cmd->a-cmd->g)>1024) &&
                         monotoneAxis(cmd->a,cmd->c,cmd->e,cmd->g) &&
                         monotoneAxis(cmd->b,cmd->d,cmd->f,cmd->h)){
                    CGRect clip=CGRectInset(CGContextGetClipBoundingBox(ctx),-width-2,-width-2);
                    addBranchCurve(ctx,clip,CGPointMake(cmd->a,cmd->b),CGPointMake(cmd->c,cmd->d),
                                   CGPointMake(cmd->e,cmd->f),CGPointMake(cmd->g,cmd->h),12);
                }else{
                    CGContextAddCurveToPoint(ctx,cmd->c,cmd->d,cmd->e,cmd->f,cmd->g,cmd->h);
                }
                CGContextStrokePath(ctx);
                if(dash)CGContextSetLineDash(ctx,0,NULL,0);
                break;
            }

            case CMD_TEXT_SHAPED: {
                uint32_t c=cmd->color;
                if(!hasFill || lastFill!=c){CGContextSetFillColorWithColor(ctx,cgColor(c));lastFill=c;hasFill=true;}
                if(!textMatrixDirty){savedTextMatrix=CGContextGetTextMatrix(ctx);textMatrixDirty=true;}
                CGContextSetTextMatrix(ctx,CGAffineTransformMake(1,0,0,-1,cmd->a,cmd->b));
                CTLineDraw((CTLineRef)cmd->obj1,ctx);
                if(cmd->flags & (TF_UNDERLINE | TF_STRIKE)){
                    double thick=cmd->f;
                    if(cmd->flags & TF_UNDERLINE)
                        CGContextFillRect(ctx,CGRectMake(cmd->a, cmd->b + cmd->d - thick*0.5, cmd->c, thick));
                    if(cmd->flags & TF_STRIKE)
                        CGContextFillRect(ctx,CGRectMake(cmd->a, cmd->b - cmd->e - thick*0.5, cmd->c, thick));
                }
                break;
            }

            case CMD_RICH: {
                [(__bridge NSAttributedString *)cmd->obj1 drawAtPoint:NSMakePoint(cmd->a,cmd->b)];
                hasFill=hasStroke=hasRoundCap=false;lastLineWidth=-1;
                break;
            }
            case CMD_TEXT_FALLBACK: {
                id content=(__bridge id)cmd->obj1;
                NSFont *f=(__bridge NSFont *)cmd->obj2;
                NSMutableParagraphStyle *p=[NSMutableParagraphStyle new];
                p.lineBreakMode=(cmd->flags & 4u) ? NSLineBreakByTruncatingMiddle : NSLineBreakByTruncatingTail;
                uint32_t align=cmd->flags & 3u;
                if(align==1u)p.alignment=NSTextAlignmentCenter;
                else if(align==2u)p.alignment=NSTextAlignmentRight;
                else p.alignment=NSTextAlignmentLeft;
                NSMutableDictionary *attrs=[NSMutableDictionary dictionaryWithObjectsAndKeys:
                    f, NSFontAttributeName,
                    ink(cmd->color), NSForegroundColorAttributeName,
                    p, NSParagraphStyleAttributeName,
                    nil];
                if(cmd->flags & 8u)attrs[NSUnderlineStyleAttributeName]=@(NSUnderlineStyleSingle);
                if(cmd->flags & 16u)attrs[NSStrikethroughStyleAttributeName]=@(NSUnderlineStyleSingle);
                NSRect bounds=NSMakeRect(cmd->a,cmd->b,cmd->c,cmd->d);
                if([content isKindOfClass:NSAttributedString.class]){
                    NSMutableAttributedString *styled=[content mutableCopy];
                    [attrs removeObjectForKey:NSFontAttributeName];
                    [styled addAttributes:attrs range:NSMakeRange(0,styled.length)];
                    [styled drawInRect:bounds];
                }else [(NSString *)content drawInRect:bounds withAttributes:attrs];
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;
            }

            case CMD_FADE: {
                CGGradientRef grad=cachedFadeGradient(cmd->color);
                if(!grad)break;
                double x=cmd->a, y=cmd->b, w=cmd->c, h=cmd->d;
                CGContextSaveGState(ctx);
                CGContextClipToRect(ctx,CGRectMake(x,y,w,h));
                CGPoint p0=cmd->flags ? CGPointMake(x+w,y) : CGPointMake(x,y);
                CGPoint p1=cmd->flags ? CGPointMake(x,y) : CGPointMake(x+w,y);
                CGContextDrawLinearGradient(ctx,grad,p0,p1,0);
                CGContextRestoreGState(ctx);
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;
            }

            case CMD_IMAGE: {
                double x=cmd->a, y=cmd->b, w=cmd->c, h=cmd->d;
                if(cmd->flags){
                    // data==true: obj1 is CGImageRef
                    drawImageUprightInFlipped(ctx,x,y,w,h,(CGImageRef)cmd->obj1);
                }else if(!isPDF){
                    // Aspect fitting can leave a fractional origin or size. Snap
                    // both in device space so the cached glyph is sampled 1:1.
                    CGRect pixels=CGRectStandardize(CGContextConvertRectToDeviceSpace(ctx,CGRectMake(x,y,w,h)));
                    CGFloat pw=MAX(1,round(pixels.size.width)), ph=MAX(1,round(pixels.size.height));
                    pixels=CGRectMake(round(CGRectGetMidX(pixels)-pw/2),round(CGRectGetMidY(pixels)-ph/2),pw,ph);
                    uint16_t pxW=(uint16_t)MIN(1024,pw), pxH=(uint16_t)MIN(1024,ph);
                    CGImageRef tinted=cachedTintedIcon((__bridge NSImage *)cmd->obj1,cmd->hash,cmd->color,pxW,pxH);
                    if(tinted){
                        CGRect r=CGRectStandardize(CGContextConvertRectToUserSpace(ctx,pixels));
                        drawImageUprightInFlipped(ctx,r.origin.x,r.origin.y,r.size.width,r.size.height,tinted);
                    }
                }else{
                    NSImage *im=(__bridge NSImage *)cmd->obj1;
                    NSRect r=NSMakeRect(x,y,w,h);
                    CGContextSaveGState(ctx);
                    CGContextBeginTransparencyLayerWithRect(ctx,r,NULL);
                    [im drawInRect:r];
                    if (cmd->color!=UINT32_MAX) {
                        [ink(cmd->color) set];
                        NSRectFillUsingOperation(r,NSCompositingOperationSourceIn);
                    }
                    CGContextEndTransparencyLayer(ctx);
                    CGContextRestoreGState(ctx);
                    hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                }
                break;
            }

            case CMD_GRID: {
                double x=cmd->a, y=cmd->b, w=cmd->c, h=cmd->d;
                double originX=cmd->e, originY=cmd->f, step=cmd->g;
                if(!(w>0 && h>0 && step>=1.0))break;
                const double r=0.8;
                double ox=fmod(originX-(x-r), step);
                if(ox<0)ox+=step;
                double startX=(x-r)+ox;
                double oy=fmod(originY-(y-r), step);
                if(oy<0)oy+=step;
                double startY=(y-r)+oy;
                double endX=x+w+r, endY=y+h+r;
                if(startX>endX || startY>endY)break;
                long cols=(long)floor((endX-startX)/step)+1;
                long rows=(long)floor((endY-startY)/step)+1;
                if(cols<=0 || rows<=0)break;
                if(cols>4096)cols=4096;
                if(rows>4096)rows=4096;
                double lineEndX=startX+(double)(cols-1)*step+0.01;

                CGContextSaveGState(ctx);
                CGContextClipToRect(ctx,CGRectMake(x,y,w,h));
                CGContextSetStrokeColorWithColor(ctx,cgColor(cmd->color));
                CGContextSetLineWidth(ctx,r*2.0);
                CGContextSetLineCap(ctx,kCGLineCapRound);
                CGFloat dash[2]={(CGFloat)0.001, (CGFloat)(step-0.001)};
                CGContextSetLineDash(ctx,0,dash,2);

                CGPoint segs[512];
                size_t nPts=0;
                for(long row=0;row<rows;row++){
                    double gy=startY+(double)row*step;
                    segs[nPts++]=CGPointMake(startX,gy);
                    segs[nPts++]=CGPointMake(lineEndX,gy);
                    if(nPts==512){
                        CGContextStrokeLineSegments(ctx,segs,nPts);
                        nPts=0;
                    }
                }
                if(nPts)CGContextStrokeLineSegments(ctx,segs,nPts);
                CGContextRestoreGState(ctx);
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;
            }

            case CMD_WATERMARK: {
                CTLineRef line=(CTLineRef)cmd->obj1;
                if(!line)break;
                double x=cmd->a, y=cmd->b, w=cmd->c, h=cmd->d;
                double originX=cmd->e, originY=cmd->f, effZoom=cmd->g, angle=cmd->h;
                double opacity=cmd->p0;
                if(!(w>0 && h>0 && effZoom>0 && opacity>0))break;
                CGFloat asc=0, desc=0, lead=0;
                double textW=CTLineGetTypographicBounds(line,&asc,&desc,&lead);
                double textH=asc+desc;
                if(!(textW>0 && textH>0))break;
                double tileW=0, tileH=0;
                watermarkSpacing(textW,textH,effZoom,cmd->flags,&tileW,&tileH);
                if(!(tileW>0 && tileH>0))break;

                double rad=angle*(M_PI/180.0);
                double ca=cos(rad), sa=sin(rad);
                double cx[4]={x-originX, x+w-originX, x-originX, x+w-originX};
                double cy[4]={y-originY, y-originY, y+h-originY, y+h-originY};
                double minX=1e30, maxX=-1e30, minY=1e30, maxY=-1e30;
                for(int k=0;k<4;k++){
                    double lx=cx[k]*ca+cy[k]*sa;
                    double ly=-cx[k]*sa+cy[k]*ca;
                    if(lx<minX)minX=lx;
                    if(lx>maxX)maxX=lx;
                    if(ly<minY)minY=ly;
                    if(ly>maxY)maxY=ly;
                }
                long col0=(long)floor((minX-textW*0.5)/tileW)-1;
                long col1=(long)ceil((maxX+textW*0.5)/tileW)+1;
                long row0=(long)floor((minY-textH*0.5)/tileH)-1;
                long row1=(long)ceil((maxY+textH*0.5)/tileH)+1;
                long cols=col1-col0+1;
                long rows=row1-row0+1;
                if(cols<=0 || rows<=0)break;

                const long maxTiles=400;
                const long maxIters=1024;
                long stride=1;
                while(stride<1048576 && ((double)(cols+stride-1)/(double)stride)*((double)(rows+stride-1)/(double)stride)>(double)maxTiles) stride*=2;
                col0=(long)floor((double)col0/(double)stride)*stride;
                row0=(long)floor((double)row0/(double)stride)*stride;

                CGAffineTransform prevTM=CGContextGetTextMatrix(ctx);
                CGContextSaveGState(ctx);
                CGContextClipToRect(ctx,CGRectMake(x,y,w,h));
                CGContextSetAlpha(ctx,opacity);
                CGContextSetFillColorWithColor(ctx,cgColor(cmd->color));
                CGContextTranslateCTM(ctx,originX,originY);
                CGContextRotateCTM(ctx,rad);

                double baselineShift=(asc-desc)*0.5;
                long drawn=0, iters=0;
                for(long row=row0;row<=row1 && drawn<maxTiles && iters<maxIters;row+=stride){
                    double stagger=(row&1) ? 0.0 : (tileW*0.5);
                    double ty=((double)row+0.5)*tileH;
                    for(long col=col0;col<=col1 && drawn<maxTiles && iters<maxIters;col+=stride){
                        iters++;
                        double tx=(double)col*tileW+stagger;
                        if(tx+textW*0.5<minX || tx-textW*0.5>maxX || ty+textH*0.5<minY || ty-textH*0.5>maxY)continue;
                        CGContextSetTextMatrix(ctx,CGAffineTransformMake(1,0,0,-1,tx-textW*0.5,ty+baselineShift));
                        CTLineDraw(line,ctx);
                        drawn++;
                    }
                }
                CGContextRestoreGState(ctx);
                CGContextSetTextMatrix(ctx,prevTM);
                hasFill=hasStroke=hasRoundCap=false; lastLineWidth=-1.0;
                break;
            }
        }
    }
    if(textMatrixDirty)CGContextSetTextMatrix(ctx,savedTextMatrix);
}

void lb_begin(void) { pool=objc_autoreleasePoolPush(); drawListReset(&nextList); }
// Refresh the main window underneath the open settings panel.
void lb_end_background(void) {
    drawListMove(&previousList, &nextList);
    surface.needsDisplay=YES;
    objc_autoreleasePoolPop(pool); pool=NULL;
}
void lb_end(void) {
    drawListMove(&frameList, &nextList);
    NSView *view=settings ? settings.contentView : surface;
    view.needsDisplay=YES;
    [view.window displayIfNeeded];
    objc_autoreleasePoolPop(pool); pool=NULL;
}
void lb_fade_group(bool start,double alpha) {
    DrawCmd *cmd=drawListPush(&nextList,CMD_FADE_GROUP);
    if(!cmd)return;
    cmd->flags=start ? 1 : 0;
    cmd->a=alpha;
}
// Keep only the last open pane's draw commands, never its hit regions.
// Replaying those commands during close cannot capture a click.
void lb_pane(uint64_t side,uint64_t phase,double alpha) {
    static DrawList contents[2];
    static size_t first[2];
    if(side>1)return;
    switch(phase){
        case 1:
            if(alpha<1)lb_fade_group(true,alpha);
            first[side]=nextList.count;
            break;
        case 2:
            drawListReset(&contents[side]);
            if(nextList.count>first[side])
                drawListCopyRange(&contents[side],&nextList,first[side],nextList.count-first[side]);
            if(alpha<1)lb_fade_group(false,alpha);
            break;
        case 3:
            if(!contents[side].count)return;
            drawListCopyRange(&nextList,&contents[side],0,contents[side].count);
            break;
        default: drawListReset(&contents[side]);break;
    }
}
// One system material behind the editor. Use an opaque base in snapshots and
// when Reduce Transparency is on. Copying also clears the previous frame.
void lb_backdrop(double w,double h,uint32_t c) {
    DrawCmd *cmd=drawListPush(&nextList,CMD_BACKDROP);
    if(!cmd)return;
    cmd->a=w; cmd->b=h; cmd->color=c;
}

// A small resizable image keeps the corners and shadow at their original size.
// Never blur a full canvas or the map underneath the toolbars while panning.
void lb_plate(double x,double y,double w,double h,double radius,uint32_t c,double blur,double opacity) {
    DrawCmd *cmd=drawListPush(&nextList,CMD_PLATE);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h;
    cmd->e=radius; cmd->f=blur; cmd->g=opacity; cmd->color=c;
}

void lb_round_clip(double x,double y,double w,double h,double radius) {
    DrawCmd *cmd=drawListPush(&nextList,CMD_ROUND_CLIP);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h; cmd->e=radius;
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
static NSString *xmlAttr(NSString *text) {
    return [[xmlText(text) stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"] stringByReplacingOccurrencesOfString:@"'" withString:@"&apos;"];
}
static NSString *dashAttr(uint64_t pattern,double width) {
    if(!pattern)return @"";
    CGFloat dash[4];
    if(branchDash(pattern,width,dash)==4)
        return [NSString stringWithFormat:@"stroke-dasharray='%g %g %g %g'",dash[0],dash[1],dash[2],dash[3]];
    return [NSString stringWithFormat:@"stroke-dasharray='%g %g'",dash[0],dash[1]];
}
void lb_pattern_box(double x,double y,double w,double h,double r,uint32_t c,double stroke,uint64_t pattern) {
    if(svg){
        [svg appendFormat:@"<rect x='%g' y='%g' width='%g' height='%g' rx='%g' %@='#%06x' stroke-width='%g' stroke-linecap='round' %@%@/>",x,y,w,h,r,stroke?@"fill='none' stroke":@"fill",c&0xffffff,stroke,dashAttr(pattern,stroke),svgOpacity(paintAlpha(c))];return;
    }
    DrawCmd *cmd=drawListPush(&nextList,CMD_BOX);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h; cmd->e=r; cmd->f=stroke; cmd->color=c; cmd->flags=(uint32_t)pattern;
}
void lb_topic_shape(uint64_t shape,double x,double y,double w,double h,double r,uint32_t c,double stroke,uint64_t pattern) {
    if(shape<ShapeEllipse || shape>=ShapeCount){lb_pattern_box(x,y,w,h,r,c,stroke,pattern);return;}
    if(svg){
        if(shape==ShapeEllipse){
            [svg appendFormat:@"<ellipse cx='%g' cy='%g' rx='%g' ry='%g'",x+w/2,y+h/2,w/2,h/2];
        }else{
            CGPoint points[8];
            size_t n=topicVertices(shape,CGRectMake(x,y,w,h),points);
            [svg appendString:@"<polygon points='"];
            for(size_t i=0;i<n;i++)[svg appendFormat:@"%g,%g ",points[i].x,points[i].y];
            [svg appendString:@"'"];
        }
        [svg appendFormat:@" %@='#%06x' stroke-width='%g' stroke-linejoin='round' stroke-linecap='round' %@%@/>",
            stroke?@"fill='none' stroke":@"fill",c&0xffffff,stroke,dashAttr(pattern,stroke),svgOpacity(paintAlpha(c))];
        return;
    }
    DrawCmd *cmd=drawListPush(&nextList,CMD_BOX);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h; cmd->f=stroke; cmd->color=c;
    cmd->flags=(uint32_t)pattern; cmd->shape=(uint8_t)shape;
}
void lb_box(double x,double y,double w,double h,double r,uint32_t c,double stroke) {
    lb_pattern_box(x,y,w,h,r,c,stroke,0);
}
void lb_clip(double x,double y,double w,double h) {
    DrawCmd *cmd=drawListPush(&nextList,CMD_CLIP);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h;
}
void lb_pattern_line(double x,double y,double a,double b,double d,double e,double u,double v,double width,uint32_t color,uint64_t dash) {
    if(svg){
        [svg appendFormat:@"<path fill='none' stroke='#%06x' stroke-width='%g' stroke-linecap='round' %@%@ d='M%g,%g C%g,%g %g,%g %g,%g'/>",color&0xffffff,width,dashAttr(dash,width),svgOpacity(paintAlpha(color)),x,y,a,b,d,e,u,v];return;
    }
    DrawCmd *cmd=drawListPush(&nextList,CMD_LINE);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=a; cmd->d=b; cmd->e=d; cmd->f=e; cmd->g=u; cmd->h=v;
    cmd->p0=width; cmd->color=color; cmd->flags=(uint32_t)dash;
}
void lb_line(double x,double y,double a,double b,double d,double e,double u,double v,double width,uint32_t color,bool dash) {
    lb_pattern_line(x,y,a,b,d,e,u,v,width,color,dash?3:0);
}
static double measureString(NSString *s,double size,bool bold) {
    NSDictionary *attrs=@{NSFontAttributeName:font(size,bold)};
    if(tfFamilyLen>tfPrimaryLen)return styledText(s,attrs,size,bold).size.width;
    return [s sizeWithAttributes:attrs].width;
}
// Keep the outer grapheme clusters intact, including joined emoji.
double lb_caption_min(SLICE(t),double size) {
    NSString *name=TXT(t);
    if(!name.length)return 0;
    NSRange first=[name rangeOfComposedCharacterSequenceAtIndex:0];
    NSRange last=[name rangeOfComposedCharacterSequenceAtIndex:name.length-1];
    NSString *sample=name;
    if(NSMaxRange(first)<last.location)
        sample=[NSString stringWithFormat:@"%@…%@",[name substringWithRange:first],[name substringWithRange:last]];
    return ceil([sample sizeWithAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:size]}].width);
}
double lb_measure(SLICE(t), double size,bool bold) {
    if(!tLen)return 0;
    if(tLen<=256){
        bool italic=(tfFlags & TF_ITALIC)!=0;
        uint64_t bits=doubleBits(size);
        uint64_t h=fnv1a(t,tLen) ^ (bits*0x9e3779b97f4a7c15ULL) ^
            (bold?0x517cc1b727220a95ULL:0ULL) ^
            (italic?0xbf58476d1ce4e5b9ULL:0ULL) ^
            (tfFamilyHash*0x94d049bb133111ebULL);
        MeasureEntry *way=measureCache[h & (MEASURE_SETS-1)];
        for(int w=0;w<2;w++){
            MeasureEntry *e=&way[w];
            if(e->used && e->hash==h && e->len==tLen && e->sizeBits==bits &&
               e->bold==bold && e->italic==italic &&
               e->familyHash==tfFamilyHash && e->familyLen==tfFamilyLen &&
               (!tfFamilyLen || (e->family && !memcmp(e->family,tfFamily,tfFamilyLen))) &&
               !memcmp(e->bytes,t,tLen)){
                e->stamp=++measureClock;
                return e->width;
            }
        }
        double width;
        @autoreleasepool {width=measureString(TXT(t),size,bold);}
        MeasureEntry *slot=(!way[0].used || (way[1].used && way[0].stamp<way[1].stamp)) ? &way[0] : &way[1];
        slot->used=false;
        free(slot->bytes); slot->bytes=NULL;
        free(slot->family); slot->family=NULL;
        char *bCopy=(char *)malloc(tLen);
        char *fCopy=tfFamilyLen ? (char *)malloc(tfFamilyLen) : NULL;
        if(bCopy && (!tfFamilyLen || fCopy)){
            memcpy(bCopy,t,tLen);
            if(fCopy)memcpy(fCopy,tfFamily,tfFamilyLen);
            slot->bytes=bCopy; slot->family=fCopy;
            slot->hash=h; slot->sizeBits=bits; slot->familyHash=tfFamilyHash;
            slot->len=(uint16_t)tLen; slot->familyLen=tfFamilyLen;
            slot->bold=bold; slot->italic=italic;
            slot->used=true; slot->width=width; slot->stamp=++measureClock;
        }else{
            free(bCopy); free(fCopy);
        }
        return width;
    }
    @autoreleasepool {return measureString(TXT(t),size,bold);}
}
// Use the same font and cluster boundaries for layout, display and export.
// Keep every grapheme, including joined emoji and accented characters.
uint64_t lb_wrap(SLICE(t),double size,bool bold,double width) {
    @autoreleasepool {
        NSString *source=[TXT(t) stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
        NSMutableArray *lines=[NSMutableArray array];
        for(NSString *part in [source componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]){
            if(!part.length){[lines addObject:@""];continue;}
            NSAttributedString *text=styledText(part,@{NSFontAttributeName:font(size,bold)},size,bold);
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
static NSString *svgTextRuns(NSString *s) {
    NSString *face=cjkFamily();
    if(!face.length)return xmlText(s);
    NSMutableString *out=[NSMutableString string];
    NSUInteger start=0;
    for(NSTextCheckingResult *run in cjkRuns(s)){
        NSRange range=[s rangeOfComposedCharacterSequencesForRange:run.range];
        if(range.location<start)continue;
        [out appendString:xmlText([s substringWithRange:NSMakeRange(start,range.location-start)])];
        [out appendFormat:@"<tspan font-family='&quot;%@&quot;,system-ui,sans-serif'>%@</tspan>",
            xmlAttr(face),xmlText([s substringWithRange:range])];
        start=NSMaxRange(range);
    }
    [out appendString:xmlText([s substringFromIndex:start])];
    return out;
}
static void drawText(SLICE(t),double x,double y,double w,double h,double size,uint32_t c,bool bold,bool center,BOOL middle) {
    uint32_t align=(tfFlags & TF_LEFT) ? 0u : ((tfFlags & TF_RIGHT) ? 2u : (center ? 1u : 0u));
    if(svg){
        NSString *s=TXT(t);
        double tx=(align==1u) ? (x+w/2) : ((align==2u) ? (x+w) : x);
        NSString *anchor=(align==1u) ? @"middle" : ((align==2u) ? @"end" : @"start");
        NSString *famAttr=@"system-ui,sans-serif";
        if(tfPrimaryLen>0){
            NSString *fam=[[NSString alloc] initWithBytes:tfFamily length:tfPrimaryLen encoding:NSUTF8StringEncoding];
            if(fam.length)famAttr=[NSString stringWithFormat:@"&quot;%@&quot;,system-ui,sans-serif",xmlAttr(fam)];
        }
        NSString *styleAttr=(tfFlags & TF_ITALIC) ? @" font-style='italic'" : @"";
        NSString *decAttr=@"";
        if((tfFlags & TF_UNDERLINE) && (tfFlags & TF_STRIKE))decAttr=@" text-decoration='underline line-through'";
        else if(tfFlags & TF_UNDERLINE)decAttr=@" text-decoration='underline'";
        else if(tfFlags & TF_STRIKE)decAttr=@" text-decoration='line-through'";
        [svg appendFormat:@"<text x='%g' y='%g' fill='#%06x' text-anchor='%@' font-family='%@' font-weight='%d' font-size='%g'%@%@%@>%@</text>",
            tx,y+h/2+size*0.35,c&0xffffff,anchor,famAttr,(tfFlags>>8)?(int)(tfFlags>>8)*100:(bold?600:400),size,styleAttr,decAttr,svgOpacity(paintAlpha(c)),svgTextRuns(s)];
        return;
    }
    if(!tLen)return;
    const FontEntry *fe=cachedFont(size,bold);
    double line=fe->lineHeight;
    double top=y+floor((h-line)/2);
    double width=0;
    CTLineRef shaped=shapedLineFast(t,tLen,size,bold,fe,&width);
    if(shaped && width<=w){
        DrawCmd *cmd=drawListPush(&nextList,CMD_TEXT_SHAPED);
        if(!cmd)return;
        cmd->a=(align==1u) ? (x+(w-width)/2) : ((align==2u) ? (x+w-width) : x);
        cmd->b=top+fe->ascenderCeil;
        cmd->c=width;
        cmd->d=fe->underlineOffset;
        cmd->e=fe->strikeOffset;
        cmd->f=fe->lineThickness;
        cmd->color=c;
        cmd->flags=tfFlags & (TF_UNDERLINE | TF_STRIKE);
        cmd->obj1=CFRetain(shaped);
        return;
    }
    NSString *s=TXT(t);
    DrawCmd *cmd=drawListPush(&nextList,CMD_TEXT_FALLBACK);
    if(!cmd)return;
    cmd->a=x; cmd->b=top; cmd->c=w; cmd->d=line+2;
    cmd->color=c;
    cmd->flags=(align & 3u) | (middle?4u:0u) | ((tfFlags & TF_UNDERLINE)?8u:0u) | ((tfFlags & TF_STRIKE)?16u:0u);
    cmd->obj1=CFBridgingRetain(tfFamilyLen>tfPrimaryLen ? (id)styledText(s,@{NSFontAttributeName:(__bridge NSFont *)fe->font},size,bold) : (id)s);
    cmd->obj2=CFRetain(fe->font);
}
void lb_text(SLICE(t),double x,double y,double w,double h,double size,uint32_t c,bool bold,bool center) {
    drawText(t,tLen,x,y,w,h,size,c,bold,center,NO);
}
void lb_caption(SLICE(t),double x,double y,double w,double h,double size,uint32_t c,bool bold,bool center) {
    drawText(t,tLen,x,y,w,h,size,c,bold,center,YES);
}
void lb_fade(double x,double y,double w,double h,uint32_t c,bool right) {
    DrawCmd *cmd=drawListPush(&nextList,CMD_FADE);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h; cmd->color=c; cmd->flags=right ? 1 : 0;
}
void lb_grid(double x,double y,double w,double h,double originX,double originY,double step,uint32_t color) {
    if(svg)return;
    if(!isfinite(x)||!isfinite(y)||!isfinite(w)||!isfinite(h)||!isfinite(originX)||!isfinite(originY)||!isfinite(step))return;
    if(!(w>0 && h>0 && step>0))return;
    if(step<4.0)step=4.0;
    DrawCmd *cmd=drawListPush(&nextList,CMD_GRID);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h;
    cmd->e=originX; cmd->f=originY; cmd->g=step;
    cmd->color=color;
}
void lb_watermark(SLICE(text),double x,double y,double w,double h,double originX,double originY,double zoom,double angle,double opacity,uint64_t density,uint32_t color,double size,bool bold) {
    if(!text || !textLen)return;
    if(!isfinite(x)||!isfinite(y)||!isfinite(w)||!isfinite(h)||!isfinite(originX)||!isfinite(originY)||!isfinite(zoom)||!isfinite(angle)||!isfinite(opacity))return;
    if(!(w>0 && h>0 && zoom>0))return;
    if(opacity<=0.0001)return;
    if(opacity>1.0)opacity=1.0;
    if(angle<-90.0)angle=-90.0;
    else if(angle>90.0)angle=90.0;
    double fontSize=size*zoom;
    if(fontSize<1.0)return;
    if(fontSize>256.0)fontSize=256.0;
    double effZoom=fontSize/size;
    uint32_t dens=(density>2) ? 2u : (uint32_t)density;

    double textW=0, asc=0, desc=0;
    CTLineRef line=cachedWatermarkLine(text,textLen,fontSize,bold,&textW,&asc,&desc);
    if(!line)return;
    if(svg){
        double tileW=0, tileH=0;
        watermarkSpacing(textW,asc+desc,effZoom,dens,&tileW,&tileH);
        if(!(tileW>0 && tileH>0))return;
        static uint64_t svgWatermarkId;
        uint64_t pid=++svgWatermarkId;
        double ph=tileH*2.0;
        double y0=tileH*0.5+fontSize*0.35;
        double y1=tileH*1.5+fontSize*0.35;
        double colorAlpha=paintAlpha(color);
        double effOpacity=opacity*colorAlpha;
        NSString *escaped=xmlText(TXT(text));
        NSString *family=@"system-ui,sans-serif";
        if(tfFamilyLen){
            NSString *name=[[NSString alloc] initWithBytes:tfFamily length:tfPrimaryLen encoding:NSUTF8StringEncoding];
            if(name.length)family=[NSString stringWithFormat:@"&quot;%@&quot;,system-ui,sans-serif",xmlAttr(name)];
        }
        [svg appendFormat:
            @"<defs><pattern id='lb-wm-%llu' patternUnits='userSpaceOnUse' width='%g' height='%g' patternTransform='translate(%g,%g) rotate(%g)'>"
            @"<text x='%g' y='%g' fill='#%06x' text-anchor='middle' font-family='%@' font-weight='%d' font-size='%g'>%@</text>"
            @"<text x='0' y='%g' fill='#%06x' text-anchor='middle' font-family='%@' font-weight='%d' font-size='%g'>%@</text>"
            @"<text x='%g' y='%g' fill='#%06x' text-anchor='middle' font-family='%@' font-weight='%d' font-size='%g'>%@</text>"
            @"</pattern></defs>"
            @"<rect x='%g' y='%g' width='%g' height='%g' fill='url(#lb-wm-%llu)' opacity='%g'/>",
            (unsigned long long)pid, tileW, ph, originX, originY, angle,
            tileW*0.5, y0, color&0xffffff, family, bold?600:400, fontSize, escaped,
            y1, color&0xffffff, family, bold?600:400, fontSize, escaped,
            tileW, y1, color&0xffffff, family, bold?600:400, fontSize, escaped,
            x, y, w, h, (unsigned long long)pid, effOpacity];
        return;
    }
    DrawCmd *cmd=drawListPush(&nextList,CMD_WATERMARK);
    if(!cmd)return;
    cmd->a=x; cmd->b=y; cmd->c=w; cmd->d=h;
    cmd->e=originX; cmd->f=originY; cmd->g=effZoom; cmd->h=angle;
    cmd->p0=opacity;
    cmd->color=color;
    cmd->flags=dens;
    cmd->obj1=CFRetain(line);
}
void lb_image(SLICE(t),double x,double y,double w,double h,uint32_t color,bool data) {
    if(!tLen)return;
    if(svg){
        NSString *key=TXT(t);
        NSData *bytes=[[NSData alloc]initWithBase64EncodedString:key options:0];
        if(data && bytes.length>8 && !memcmp(bytes.bytes,"\x89PNG\r\n\x1a\n",8)) [svg appendFormat:@"<image x='%g' y='%g' width='%g' height='%g' href='data:image/png;base64,%@'/>",x,y,w,h,[bytes base64EncodedStringWithOptions:0]];
        return;
    }
    uint64_t hash=fnv1a(t,tLen);
    if(data){
        DataImageEntry *way=dataImageCache[hash & (DATA_IMG_SETS-1)];
        CGImageRef cg=NULL; double iw=0, ih=0;
        for(int k=0;k<2;k++){
            DataImageEntry *e=&way[k];
            if(e->cgImage && e->hash==hash && e->len==tLen && !memcmp(e->bytes,t,tLen)){
                e->stamp=++dataImageClock;
                cg=CGImageRetain(e->cgImage); iw=e->w; ih=e->h;
                break;
            }
        }
        if(!cg){
            NSString *key=TXT(t);
            NSData *raw=[[NSData alloc]initWithBase64EncodedString:key options:0];
            if(!raw.length)return;
            CGImageSourceRef src=CGImageSourceCreateWithData((__bridge CFDataRef)raw,NULL);
            if(!src)return;
            cg=CGImageSourceCreateImageAtIndex(src,0,NULL);
            CFRelease(src);
            if(!cg)return;
            iw=CGImageGetWidth(cg); ih=CGImageGetHeight(cg);
            // The draw list owns one reference. Cache only if the decoded
            // pixels and the complete comparison key fit within the budget.
            const size_t limit=16*1024*1024;
            size_t row=CGImageGetBytesPerRow(cg), height=CGImageGetHeight(cg);
            if(height && tLen<limit && row<=(limit-tLen)/height){
                size_t cost=row*height+tLen;
                DataImageEntry *slot=(!way[0].cgImage || (way[1].cgImage && way[0].stamp<way[1].stamp)) ? &way[0] : &way[1];
                while(dataImageBytes-slot->bytesCost+cost>limit){
                    DataImageEntry *old=NULL;
                    for(size_t i=0;i<DATA_IMG_SETS;i++)for(int j=0;j<2;j++){
                        DataImageEntry *e=&dataImageCache[i][j];
                        if(e!=slot && e->cgImage && (!old || e->stamp<old->stamp))old=e;
                    }
                    if(!old)break;
                    CGImageRelease(old->cgImage);
                    free(old->bytes);
                    dataImageBytes-=old->bytesCost;
                    *old=(DataImageEntry){0};
                }
                uint8_t *bytes=malloc(tLen);
                if(bytes){
                    memcpy(bytes,t,tLen);
                    if(slot->cgImage)CGImageRelease(slot->cgImage);
                    free(slot->bytes);
                    dataImageBytes=dataImageBytes-slot->bytesCost+cost;
                    *slot=(DataImageEntry){.hash=hash,.len=tLen,.bytes=bytes,.cgImage=CGImageRetain(cg),
                        .w=iw,.h=ih,.bytesCost=cost,.stamp=++dataImageClock};
                }
            }
        }
        if(iw<=0 || ih<=0){CGImageRelease(cg);return;}
        double k=MIN(w/iw,h/ih);
        DrawCmd *cmd=drawListPush(&nextList,CMD_IMAGE);
        if(!cmd){CGImageRelease(cg);return;}
        cmd->a=x+(w-k*iw)/2; cmd->b=y+(h-k*ih)/2; cmd->c=iw*k; cmd->d=ih*k;
        cmd->flags=1; cmd->obj1=cg;
        return;
    }

    NSImage *im=nil; double iw=0, ih=0;
    AssetImageEntry *way=(tLen<=256) ? assetImageCache[hash & (ASSET_SETS-1)] : NULL;
    if(way){
        for(int k=0;k<2;k++){
            AssetImageEntry *e=&way[k];
            if(e->nsImage && e->hash==hash && e->len==tLen && !memcmp(e->bytes,t,tLen)){
                e->stamp=++assetImageClock;
                im=(__bridge NSImage *)e->nsImage;
                iw=e->w; ih=e->h;
                break;
            }
        }
    }
    if(!im){
        NSString *key=TXT(t);
        im=[images objectForKey:key];
        if(!im){
            if ([key hasPrefix:@"symbol:"]) {
                im=[NSImage imageWithSystemSymbolName:[key substringFromIndex:7] accessibilityDescription:nil];
            } else {
                NSString *path=[assetRoot stringByAppendingPathComponent:key];
                if ([key isEqual:@"brand/AppIcon.svg"] && [NSBundle.mainBundle.bundleIdentifier isEqual:@"app.limbri.blood"])
                    path=[NSBundle.mainBundle pathForResource:@"AppIcon" ofType:@"icns"] ?: path;
                im=[[NSImage alloc]initWithContentsOfFile:path];
            }
            if(!im) return;
            if([key isEqual:@"brand/limbri.png"]){
                const int bw=552,bh=276;
                NSBitmapImageRep *mask=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:bw pixelsHigh:bh bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:bw*4 bitsPerPixel:32];
                CGColorSpaceRef cs=CGColorSpaceCreateDeviceRGB();
                CGContextRef bctx=CGBitmapContextCreate(mask.bitmapData,bw,bh,8,bw*4,cs,(CGBitmapInfo)kCGImageAlphaPremultipliedLast);
                CGColorSpaceRelease(cs);
                if(bctx){
                    CGContextSetInterpolationQuality(bctx,kCGInterpolationHigh);
                    CGContextDrawImage(bctx,CGRectMake(0,0,bw,bh),[im CGImageForProposedRect:NULL context:nil hints:nil]);
                    CGContextRelease(bctx);
                    unsigned char *pixels=mask.bitmapData;
                    for(int i=0;i<bw*bh;i++){
                        int lum=pixels[4*i];
                        pixels[4*i]=pixels[4*i+1]=pixels[4*i+2]=0;
                        pixels[4*i+3]=MIN(255,MAX(0,(248-lum)*255/213));
                    }
                    im=[[NSImage alloc]initWithSize:NSMakeSize(bw,bh)];[im addRepresentation:mask];
                }
            }
            [images setObject:im forKey:key];
        }
        NSSize sz=im.size; iw=sz.width; ih=sz.height;
        if(way){
            AssetImageEntry *slot=(!way[0].nsImage || (way[1].nsImage && way[0].stamp<way[1].stamp)) ? &way[0] : &way[1];
            if(slot->nsImage)CFRelease(slot->nsImage);
            slot->nsImage=NULL;
            free(slot->bytes);
            slot->bytes=(char *)malloc(tLen);
            if(slot->bytes){
                memcpy(slot->bytes,t,tLen);
                slot->hash=hash; slot->len=(uint16_t)tLen;
                slot->nsImage=CFBridgingRetain(im); slot->w=iw; slot->h=ih; slot->stamp=++assetImageClock;
            }
        }
    }
    if(iw<=0 || ih<=0)return;
    double k=MIN(w/iw,h/ih);
    DrawCmd *cmd=drawListPush(&nextList,CMD_IMAGE);
    if(!cmd)return;
    cmd->a=x+(w-k*iw)/2; cmd->b=y+(h-k*ih)/2; cmd->c=iw*k; cmd->d=ih*k;
    cmd->color=color; cmd->hash=hash; cmd->flags=0;
    cmd->obj1=CFBridgingRetain(im);
}
static NSAttributedString *richTitle(NSString *s,NSArray *spans,double size,bool bold,double z,uint32_t color) {
    uint32_t saved=tfFlags;
    NSMutableDictionary *attrs=[@{NSFontAttributeName:font(size*z,bold),
        NSForegroundColorAttributeName:ink(color)} mutableCopy];
    if(saved&TF_UNDERLINE)attrs[NSUnderlineStyleAttributeName]=@1;
    if(saved&TF_STRIKE)attrs[NSStrikethroughStyleAttributeName]=@1;
    NSMutableAttributedString *text=[styledText(s,attrs,size*z,bold) mutableCopy];
    NSDictionary *weights=@{@"Thin":@2,@"Light":@3,@"Regular":@4,@"Medium":@5,
        @"Semibold":@6,@"Bold":@7,@"Heavy":@8,@"Black":@9};
    for(NSDictionary *span in spans){
        NSUInteger a=[span[@"start"] unsignedIntegerValue],b=[span[@"end"] unsignedIntegerValue];
        if(b<=a || b>s.length)continue;
        NSRange range=NSMakeRange(a,b-a);
        NSString *face=span[@"font"];
        BOOL inherited=[face isEqualToString:@"Auto"];
        double pt=[span[@"size"] doubleValue] ?: size;
        uint32_t weight=[weights[span[@"weight"]] unsignedIntValue];
        uint32_t flags=(saved & ~[span[@"mask"] unsignedIntValue]) | [span[@"bits"] unsignedIntValue];
        tfFlags=weight ? (flags & 31u) | (weight<<8) : flags;
        BOOL strong=weight ? weight>=6 : bold;
        NSFont *f=resolveFont(inherited ? tfFamily : face.UTF8String,
            inherited ? tfPrimaryLen : [face lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
            pt*z,strong,(flags&TF_ITALIC)!=0);
        NSColor *fg=ink(color);
        NSString *hex=span[@"ink"];
        if(hex.length==7 || hex.length==9){
            unsigned value=0;
            if([[NSScanner scannerWithString:[hex substringFromIndex:1]] scanHexInt:&value])
                fg=hex.length==7 ? ink(value) : [ink(value>>8) colorWithAlphaComponent:(value&255)/255.0];
        }
        NSDictionary *runAttrs=@{NSFontAttributeName:f,NSForegroundColorAttributeName:fg,
            NSUnderlineStyleAttributeName:@((flags&TF_UNDERLINE)!=0),
            NSStrikethroughStyleAttributeName:@((flags&TF_STRIKE)!=0)};
        NSString *part=[s substringWithRange:range];
        NSAttributedString *segment=inherited ? styledText(part,runAttrs,pt*z,strong) :
            [[NSAttributedString alloc] initWithString:part attributes:runAttrs];
        [text replaceCharactersInRange:range withAttributedString:segment];
        tfFlags=saved;
    }
    return text;
}

static void richSVG(NSAttributedString *line,double x,double y,NSString *anchor) {
    [svg appendFormat:@"<text x='%g' y='%g' text-anchor='%@' xml:space='preserve'>",x,y,anchor];
    [line enumerateAttributesInRange:NSMakeRange(0,line.length) options:0 usingBlock:^(NSDictionary *attrs,NSRange r,BOOL *stop){
        NSFont *f=attrs[NSFontAttributeName];
        NSColor *c=[attrs[NSForegroundColorAttributeName] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        unsigned rgb=((unsigned)round(c.redComponent*255)<<16)|((unsigned)round(c.greenComponent*255)<<8)|(unsigned)round(c.blueComponent*255);
        int weight=400;
        CGFloat value=[f.fontDescriptor.fontAttributes[NSFontTraitsAttribute][NSFontWeightTrait] doubleValue];
        CGFloat best=100;
        for(int i=2;i<=9;i++){
            CGFloat error=fabs(value-systemWeight(i,false));
            if(error<best){weight=i*100;best=error;}
        }
        BOOL under=[attrs[NSUnderlineStyleAttributeName] boolValue],strike=[attrs[NSStrikethroughStyleAttributeName] boolValue];
        NSString *dec=under ? (strike ? @"underline line-through" : @"underline") : (strike ? @"line-through" : @"none");
        NSString *style=([[NSFontManager sharedFontManager] traitsOfFont:f] & NSItalicFontMask) || f.matrix[2]!=0 ? @"italic" : @"normal";
        NSString *name=f.familyName;
        [svg appendFormat:@"<tspan font-family='%@' font-size='%g' font-weight='%d' font-style='%@' fill='#%06x' text-decoration='%@'%@>%@</tspan>",
            [name hasPrefix:@"."] ? @"system-ui,sans-serif" : xmlAttr(name),f.pointSize,weight,style,rgb,dec,svgOpacity(c.alphaComponent),xmlText([line.string substringWithRange:r])];
    }];
    [svg appendString:@"</text>"];
}

// One Core Text line-break pass serves layout, display-list replay and SVG.
// Measure at logical size so zooming cannot move a word onto another line.
uint64_t lb_rich(SLICE(t),SLICE(runs),double size,bool bold,double z,uint32_t color,
                 double x,double y,double w,double h,uint64_t mode) {
    @autoreleasepool {
        NSArray *spans=[NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:runs length:runsLen] options:0 error:nil];
        NSString *s=TXT(t);
        if(mode==2){pendingStyledTitle=richTitle(s,spans,size,bold,z,color);return 0;}
        NSAttributedString *title=richTitle(s,spans,size,bold,1,color);
        CTTypesetterRef setter=CTTypesetterCreateWithAttributedString((__bridge CFAttributedStringRef)title);
        double width=0,height=0;
        NSMutableArray<NSValue *> *lines=[NSMutableArray array];
        NSMutableArray<NSNumber *> *heights=[NSMutableArray array];
        for(NSUInteger pos=0;pos<title.length;){
            CFIndex n=CTTypesetterSuggestLineBreak(setter,pos,MAX(1,w/z));
            if(n<=0)n=[s rangeOfComposedCharacterSequenceAtIndex:pos].length;
            CTLineRef line=CTTypesetterCreateLine(setter,CFRangeMake(pos,n));
            CGFloat ascent,descent,leading;
            double len=CTLineGetTypographicBounds(line,&ascent,&descent,&leading);
            CFRelease(line);
            double step=ceil(ascent+descent+MAX(leading,0))+2;
            width=MAX(width,len);
            height+=step;
            if(mode){
                NSUInteger end=pos+n;
                while(end>pos && [[NSCharacterSet newlineCharacterSet] characterIsMember:[s characterAtIndex:end-1]])end--;
                [lines addObject:[NSValue valueWithRange:NSMakeRange(pos,end-pos)]];
                [heights addObject:@(step)];
            }
            pos+=n;
        }
        CFRelease(setter);
        if(!mode)return ((uint64_t)ceil(width)<<32)|(uint32_t)ceil(height);
        if(z!=1)title=richTitle(s,spans,size,bold,z,color);
        double align=(tfFlags&TF_LEFT) ? 0 : (tfFlags&TF_RIGHT) ? 1 : 0.5;
        double top=y+(h-height*z)*0.5;
        for(NSUInteger i=0;i<lines.count;i++){
            NSAttributedString *line=[title attributedSubstringFromRange:lines[i].rangeValue];
            double step=heights[i].doubleValue*z;
            NSSize dim=line.size;
            if(svg){
                CGFloat ascent=0,descent=0;
                CTLineRef ct=CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)line);
                CTLineGetTypographicBounds(ct,&ascent,&descent,NULL);
                CFRelease(ct);
                richSVG(line,x+w*align,top+(step+ascent-descent)/2,align==0?@"start":align==1?@"end":@"middle");
            }else{
                DrawCmd *cmd=drawListPush(&nextList,CMD_RICH);
                if(cmd){
                    cmd->a=x+(w-dim.width)*align;
                    cmd->b=top+(step-dim.height)/2;
                    cmd->obj1=CFBridgingRetain(line);
                }
            }
            top+=step;
        }
        return 0;
    }
}

void lb_edit(SLICE(text),double x,double y,double w,double h,double size,bool bold,uint32_t color,bool begin) {
    @autoreleasepool {
        if(begin && !field) {
            field=[[NSTextField alloc] initWithFrame:NSZeroRect];
            field.bezeled=NO; field.bordered=NO; field.drawsBackground=NO;
            field.focusRingType=NSFocusRingTypeNone;
            field.usesSingleLineMode=YES;
            field.cell.scrollable=YES;
            field.alignment=(tfFlags & TF_LEFT) ? NSTextAlignmentLeft : ((tfFlags & TF_RIGHT) ? NSTextAlignmentRight : NSTextAlignmentCenter);
            field.stringValue=TXT(text);
            priorText=field.stringValue.copy;
            textEdits=[NSMutableArray array];
            field.font=font(size,bold);
            if(tfFamilyLen>tfPrimaryLen)field.attributedStringValue=styledText(TXT(text),@{NSFontAttributeName:field.font},size,bold);
            field.delegate=surface;
        }else if(!field || begin)return;
        // A redraw may reposition the field, but must not replace marked text
        // or change the user's selection while an IME is composing.
        NSColor *fg=ink(color);
        // AppKit uses the field's appearance for the inactive selection too.
        // A light canvas can have a dark topic and vice versa.
        if(begin)field.appearance=[NSAppearance appearanceNamed:fg.brightnessComponent>0.7 ?
            NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        if(begin)field.textColor=fg;
        if(begin && pendingStyledTitle)field.attributedStringValue=pendingStyledTitle;
        CGFloat height=ceil(field.cell.cellSize.height);
        NSRect rect=NSMakeRect(round(x),round(y+(h-height)/2),round(w),height);
        if(!NSEqualRects(rect,field.frame))field.frame=rect;
        if(begin){
            [surface addSubview:field];
            [window makeFirstResponder:field];
            if(pendingStyledTitle){
                NSTextView *textView=(NSTextView *)field.currentEditor;
                [textView.textStorage setAttributedString:pendingStyledTitle];
                pendingStyledTitle=nil;
            }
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
// Keep a draft in memory while the sidebar is hidden. Never transfer the
// editor (or its undo history) between maps, and never write a draft to disk.
uint64_t lb_composer(uint64_t mode,SLICE(scope),double x,double y,double w,double h) {
    @autoreleasepool {
        if(!surface || (!mode && !composer))return 0;
        if(mode==6)return draftBytes;
        if(mode==7)return draftValid;
        // Restoring a question never replaces a new draft. A shortcut appends
        // a new line in the native undo stack, including while text is selected.
        if(mode==5 || mode==8){
            NSTextView *input=composer.documentView;
            if(!composer.superview || (mode==5 && input.string.length) || input.hasMarkedText)return 0;
            [window makeFirstResponder:input];
            NSString *addition=TXT(scope);
            if(input.string.length && ![input.string hasSuffix:@"\n"])addition=[@"\n" stringByAppendingString:addition];
            [input breakUndoCoalescing];
            [input insertText:addition replacementRange:NSMakeRange(input.string.length,0)];
            return draftBytes;
        }
        NSString *identifier=TXT(scope);
        BOOL discard=!identifier.length || ![identifier isEqual:composerScope];
        if(composer && (!mode || discard)){
            if(composingDraft())[window makeFirstResponder:surface];
            [composer removeFromSuperview];
            if(discard){
                [NSNotificationCenter.defaultCenter removeObserver:surface name:NSTextDidChangeNotification object:composer.documentView];
                composer=nil;composerScope=nil;draftBytes=0;draftContentHeight=0;draftValid=NO;
            }
        }
        if(mode==1){
            NSRect frame=NSMakeRect(round(x),round(y),round(w),round(h));
            if(!composer) {
                composerScope=identifier;
                composer=LimbriTextArea(frame,@"",localized(@"输入想法或粘贴大纲",@"Ideas or outline"));
                [NSNotificationCenter.defaultCenter addObserver:surface selector:@selector(draftChanged:)
                    name:NSTextDidChangeNotification object:composer.documentView];
            }
            NSTextView *input=composer.documentView;
            input.minSize=NSMakeSize(0,NSHeight(frame));
            if(!NSEqualRects(composer.frame,frame)){
                composer.frame=frame;
                if(composingDraft() && !input.hasMarkedText)[input scrollRangeToVisible:input.selectedRange];
            }
            if(!composer.superview)[surface addSubview:composer];
            return draftBytes;
        }else if(mode==4){
            if(draftMaxHeight!=h || (composer && NSWidth(composer.frame)!=round(w))){
                draftMaxHeight=h;
                if(composer){
                    [composer setFrameSize:NSMakeSize(round(w),NSHeight(composer.frame))];
                    draftContentHeight=draftHeight();
                }
            }
            return draftContentHeight;
        }else if(mode==2 && composer.superview){
            NSTextView *input=composer.documentView;
            return input.hasMarkedText ? 0 : stringResult(input.string);
        }else if(mode==3 && composer.superview){
            [window makeFirstResponder:composer.documentView];
        }
        return 0;
    }
}
uint64_t lb_query(uint64_t mode,SLICE(t),double x,double y,double width) {
    if(mode==0){
        if(!findField)return 0;
        BOOL focused=findField.currentEditor!=nil;
        [findField removeFromSuperview];findField=nil;confirmedQuery=nil;
        if(focused && !field && !tagField)[window makeFirstResponder:surface];
    }else if((mode==1 || mode==4) && surface){
        BOOL initial=findField==nil;
        if(initial){
            findField=[[NSTextField alloc]initWithFrame:NSZeroRect];
            findField.bordered=NO;findField.bezeled=NO;findField.drawsBackground=NO;
            findField.usesSingleLineMode=YES;findField.cell.scrollable=YES;findField.focusRingType=NSFocusRingTypeNone;
            findField.placeholderString=mode==4 ? localized(@"搜索",@"Search") : localized(@"查找主题",@"Find topics");findField.font=[NSFont systemFontOfSize:13];
            confirmedQuery=TXT(t);findField.stringValue=confirmedQuery;findField.delegate=surface;
            [surface addSubview:findField];
        }
        NSRect rect=NSMakeRect(round(x),round(y),round(width),20);
        if(!NSEqualRects(rect,findField.frame))findField.frame=rect;
        if(initial){[window makeFirstResponder:findField];[findField.currentEditor selectAll:nil];}
    }else if(mode==2 && findField){
        return stringResult(confirmedQuery);
    }else if(mode==3 && findField){
        [window makeFirstResponder:findField];[findField.currentEditor selectAll:nil];
    }
    return 0;
}
// Count grapheme clusters (including spaces), CJK characters and word runs.
// Called only on demand when the user opens the sheet statistics.
typedef struct { uint64_t words,characters; } TitleCounts;
void lb_tally(SLICE(title),TitleCounts *counts) {
    @autoreleasepool {
        NSString *s=TXT(title);
        __block BOOL inWord=NO;
        [s enumerateSubstringsInRange:NSMakeRange(0,s.length)
            options:NSStringEnumerationByComposedCharacterSequences
            usingBlock:^(NSString *g,NSRange range,NSRange enclosing,BOOL *stop) {
                counts->characters++;
                UTF32Char c=[g characterAtIndex:0];
                if(CFStringIsSurrogateHighCharacter(c) && g.length>=2)
                    c=CFStringGetLongCharacterForSurrogatePair(c,[g characterAtIndex:1]);
                BOOL ideograph=(c>=0x3400 && c<=0x9fff) || (c>=0x20000 && c<=0x323af) ||
                    (c>=0x3040 && c<=0x30ff) || (c>=0xac00 && c<=0xd7a3) || (c>=0xf900 && c<=0xfaff);
                BOOL word=!ideograph && [NSCharacterSet.alphanumericCharacterSet longCharacterIsMember:c];
                if(ideograph || (word && !inWord))counts->words++;
                inWord=word;
            }];
    }
}
bool lb_name_before(SLICE(a),SLICE(b)) {
    @autoreleasepool {return [TXT(a) localizedStandardCompare:TXT(b)]==NSOrderedAscending;}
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
extern NSString *LimbriPickColor(NSView *,NSRect,NSString *,NSString *,NSString *,BOOL,BOOL,BOOL);
extern bool LimbriColorTest(void);

uint64_t lb_pick_color(SLICE(initial),SLICE(palette),SLICE(recent),bool tag,bool alpha,
                       double x,double y,double w,double h) {
    @autoreleasepool {
        if(!surface || !window || w<=0 || h<=0)return 0;
        NSString *choice=LimbriPickColor(surface,NSMakeRect(x,y,w,h),TXT(initial),
                                          TXT(palette),TXT(recent),tag,alpha,english);
        return stringResult(choice ?: @"");
    }
}

bool lb_format_test(void) {
    @autoreleasepool {return LimbriColorTest() && LimbriPopoverTest();}
}
uint64_t lb_edit_content(SLICE(value),bool link,double x,double y,double w,double h){
    @autoreleasepool {
        NSString *updated=LimbriEditContent(surface,NSMakeRect(x,y,w,h),TXT(value),link,english);
        return updated ? stringResult(updated)+1 : 0;
    }
}
uint64_t lb_ask(SLICE(title),SLICE(detail),SLICE(choices)) {
    @autoreleasepool {
        if([NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]){
            fprintf(stderr,"Unexpected modal dialog in smoke test: %s %s\n",TXT(title).UTF8String,TXT(detail).UTF8String);
            exit(EXIT_FAILURE);
        }
        NSAlert *a=[NSAlert new]; a.messageText=TXT(title);
        NSString *body=TXT(detail);
        if(body.length>260 || [body componentsSeparatedByString:@"\n"].count>5){
            NSScrollView *preview=LimbriTextArea(NSMakeRect(0,0,360,180),body,a.messageText);
            NSTextView *text=preview.documentView;
            text.editable=NO;
            [text scrollRangeToVisible:NSMakeRange(0,0)];
            a.accessoryView=preview;
        }else a.informativeText=body;
        for(NSString *label in [TXT(choices) componentsSeparatedByString:@"|"]) [a addButtonWithTitle:label];
        return [a runModal]-NSAlertFirstButtonReturn;
    }
}
// Some map archives use application-specific extensions and have no registered UTType.
@interface MapImportFilter : NSObject <NSOpenSavePanelDelegate>
@end
@implementation MapImportFilter
- (BOOL)panel:(id)sender shouldEnableURL:(NSURL *)url {
    if(url.hasDirectoryPath) return YES;
    NSString *ext=url.pathExtension.lowercaseString;
    return [ext hasSuffix:@"mind"] || [@[@"md",@"opml",@"zip"] containsObject:ext];
}
@end
uint64_t lb_choose_import(void) {
    @autoreleasepool {
        NSOpenPanel *panel=[NSOpenPanel openPanel];
        MapImportFilter *filter __attribute__((objc_precise_lifetime))=[MapImportFilter new];
        panel.delegate=filter;
        panel.message=localized(@"选择 Markdown、OPML 或导图压缩包。",@"Choose a Markdown outline, OPML file or mind map archive.");
        return [panel runModal]==NSModalResponseOK?stringResult(panel.URL.path):0;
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
            case 1: {
                BOOL changed=[TXT(value) length]>0;
                if(window.documentEdited!=changed)window.documentEdited=changed;
                break;
            }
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
// Native tests exercise changeCount without overwriting the user's clipboard.
static NSPasteboard *topicPasteboard(void) {
    static NSPasteboard *testBoard;
    if (!window || [NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]) {
        if (!testBoard) testBoard=[NSPasteboard pasteboardWithUniqueName];
        return testBoard;
    }
    return NSPasteboard.generalPasteboard;
}
uint64_t lb_paste(void) {return stringResult([topicPasteboard() stringForType:NSPasteboardTypeString]);}
uint64_t lb_clipboard_change(void) {return (uint64_t)topicPasteboard().changeCount;}
void lb_clipboard(SLICE(t)) {
    [topicPasteboard() clearContents];
    [topicPasteboard() setString:TXT(t) forType:NSPasteboardTypeString];
}
uint64_t lb_arg(uint64_t n) {
    NSArray *args=NSProcessInfo.processInfo.arguments;
    return n<args.count?stringResult(args[n]):0;
}
// Clearing a successful save writes an empty recovery slot. Never target it,
// including via a different spelling of the data directory.
bool lb_recovery_path(SLICE(folder),SLICE(file)) {
    if(!folderLen)return false;
    NSString *path=TXT(file);
    if([path.lastPathComponent caseInsensitiveCompare:@"recovery.limbri"]!=NSOrderedSame)return false;
    NSString *parent=path.stringByDeletingLastPathComponent;
    struct stat a,b;
    return !stat(TXT(folder).fileSystemRepresentation,&a) &&
        !stat(parent.length?parent.fileSystemRepresentation:".",&b) &&
        a.st_dev==b.st_dev && a.st_ino==b.st_ino;
}
uint64_t lb_storage_test_dir(void) {
    NSString *base=NSProcessInfo.processInfo.environment[@"LIMBRI_DATA_DIR"];
    NSString *dir=[(base.length?base:NSTemporaryDirectory()) stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if(![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:nil])return 0;
    return stringResult(dir);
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
        svg=nil;drawListReset(&nextList);objc_autoreleasePoolPop(pool);pool=NULL;return ok;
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
                drawListReplay(&nextList, pdf, NO, YES, NO);
                [NSGraphicsContext restoreGraphicsState];
                CGPDFContextEndPage(pdf); CGPDFContextClose(pdf); CGContextRelease(pdf);
                ok=[bytes writeToFile:TXT(file) atomically:YES];
            }
            drawListReset(&nextList);objc_autoreleasePoolPop(pool);pool=NULL;return ok;
        }
        NSBitmapImageRep *rep=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:ceil(w) pixelsHigh:ceil(h) bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSGraphicsContext *ctx=[NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        if(ctx){
            [NSGraphicsContext saveGraphicsState];
            NSGraphicsContext.currentContext=[NSGraphicsContext graphicsContextWithCGContext:ctx.CGContext flipped:YES];
            CGContextTranslateCTM(ctx.CGContext,0,ceil(h)); CGContextScaleCTM(ctx.CGContext,1,-1);
            drawListReplay(&nextList, ctx.CGContext, NO, NO, NO);
            // Only diagnostic snapshots include the separate native text view.
            if(composer.superview && [NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] &&
               [TXT(file).lastPathComponent containsString:@"-ai-"]){
                NSBitmapImageRep *input=[composer bitmapImageRepForCachingDisplayInRect:composer.bounds];
                if(input){
                    [composer cacheDisplayInRect:composer.bounds toBitmapImageRep:input];
                    [input drawInRect:composer.frame fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                        fraction:1 respectFlipped:YES hints:nil];
                }
            }
            [NSGraphicsContext restoreGraphicsState];
            NSData *png=[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            if(!fileLen && png) {
                [NSPasteboard.generalPasteboard clearContents];
                ok=[NSPasteboard.generalPasteboard setData:png forType:NSPasteboardTypePNG];
            }else ok=[png writeToFile:TXT(file) atomically:YES];
        }
    }
    drawListReset(&nextList); objc_autoreleasePoolPop(pool); pool=NULL;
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

static NSImage *branchMenuIcon(NSString *kind, NSUInteger idx) {
    BOOL isWidth=[kind isEqual:@"branchWidth"] || [kind isEqual:@"canvasWidth"];
    BOOL isPattern=[kind isEqual:@"branchPattern"];
    BOOL isStructure=[kind isEqual:@"structure"];
    BOOL isLine=[kind isEqual:@"line"] && idx>=4 && idx<=5;
    BOOL isEnd=[kind isEqual:@"end"] && idx>=4 && idx<=6;
    if(!isWidth && !isPattern && !isStructure && !isLine && !isEnd)return nil;
    NSImage *icon=[NSImage imageWithSize:NSMakeSize(20,14) flipped:NO drawingHandler:^BOOL(NSRect dst) {
        [NSColor.blackColor setStroke];
        [NSColor.blackColor setFill];
        NSBezierPath *p=[NSBezierPath bezierPath];
        p.lineWidth=1.5;
        p.lineCapStyle=NSLineCapStyleRound;
        p.lineJoinStyle=NSLineJoinStyleRound;
        if(isWidth || isPattern){
            if(isWidth){
                BOOL canvas=[kind isEqual:@"canvasWidth"];
                if(idx==0)p.lineWidth=1.8;
                else if(canvas && idx==1)p.lineWidth=0.8;
                else p.lineWidth=1.0+0.6*(idx-(canvas ? 2 : 1));
            }else{
                CGFloat dash[4];
                size_t count=branchDash(idx<3 ? idx : idx+1,1.3,dash);
                if(count)[p setLineDash:dash count:count phase:0];
            }
            [p moveToPoint:NSMakePoint(2.5,7)];
            [p lineToPoint:NSMakePoint(17.5,7)];
        }else if(isStructure){
            if(idx==0){const CGFloat dash[2]={2,2};[p setLineDash:dash count:2 phase:0];}
            CGFloat sign=idx==3 ? -1 : 1;
            for(int i=-1;i<=1;i+=2){
                if(idx<2){
                    [p moveToPoint:NSMakePoint(2.5,7)];
                    [p lineToPoint:NSMakePoint(9,7)];
                    [p lineToPoint:NSMakePoint(9,7+i*4)];
                    [p lineToPoint:NSMakePoint(17.5,7+i*4)];
                }else{
                    [p moveToPoint:NSMakePoint(10,7+5*sign)];
                    [p lineToPoint:NSMakePoint(10,7)];
                    [p lineToPoint:NSMakePoint(10+i*6,7)];
                    [p lineToPoint:NSMakePoint(10+i*6,7-5*sign)];
                }
            }
        }else if(isLine){
            [p moveToPoint:NSMakePoint(2.5,3)];
            [p lineToPoint:NSMakePoint(7,3)];
            if(idx==4){
                [p curveToPoint:NSMakePoint(10,6) controlPoint1:NSMakePoint(8.65,3) controlPoint2:NSMakePoint(10,4.35)];
                [p lineToPoint:NSMakePoint(10,8)];
                [p curveToPoint:NSMakePoint(13,11) controlPoint1:NSMakePoint(10,9.65) controlPoint2:NSMakePoint(11.35,11)];
            }else [p lineToPoint:NSMakePoint(13,11)];
            [p lineToPoint:NSMakePoint(17.5,11)];
        }else{
            [p moveToPoint:NSMakePoint(2.5,7)];
            [p lineToPoint:NSMakePoint(idx==5 ? 10 : 16,7)];
            if(idx==4)[[NSBezierPath bezierPathWithRect:NSMakeRect(12,4,6,6)] fill];
            if(idx==5){
                [p lineToPoint:NSMakePoint(14,11)];
                [p lineToPoint:NSMakePoint(18,7)];
                [p lineToPoint:NSMakePoint(14,3)];
                [p lineToPoint:NSMakePoint(10,7)];
            }
            if(idx==6){[p moveToPoint:NSMakePoint(16,3)];[p lineToPoint:NSMakePoint(16,11)];}
        }
        [p stroke];
        return YES;
    }];
    icon.template=YES;
    return icon;
}

static NSImage *inspectorMenuIcon(NSString *kind, NSUInteger idx) {
    if([kind isEqual:@"canvasEnd"]){kind=@"end";idx++;}
    if([kind isEqual:@"canvasRoute"]){
        kind=@"line";
        if(idx==1 || idx==2)idx=3-idx;
    }
    NSImage *branch=branchMenuIcon(kind,idx);
    if(branch)return branch;
    BOOL isShape=[kind isEqualToString:@"shape"];
    BOOL isLine=[kind isEqualToString:@"line"];
    BOOL isEnd=[kind isEqualToString:@"end"];
    BOOL isBorder=[kind isEqualToString:@"border"];
    if(!isShape && !isLine && !isEnd && !isBorder)return nil;
    if(idx>=(isShape ? ShapeCount : 4))return nil;
    NSSize sz=NSMakeSize(20,14);
    NSImage *img=[NSImage imageWithSize:sz flipped:isShape drawingHandler:^BOOL(NSRect dst) {
        [NSColor.blackColor setStroke];
        [NSColor.blackColor setFill];
        if(isShape){
            NSRect r=NSMakeRect(2.5,2.5,15,9);
            if(idx>=ShapeEllipse){
                CGContextRef ctx=NSGraphicsContext.currentContext.CGContext;
                CGContextSetLineWidth(ctx,1.4);
                CGContextSetLineJoin(ctx,kCGLineJoinRound);
                CGContextBeginPath(ctx);
                addTopicPath(ctx,idx,r);
                CGContextStrokePath(ctx);
                return YES;
            }
            NSBezierPath *p=nil;
            if(idx==0){
                p=[NSBezierPath bezierPathWithRoundedRect:r xRadius:3 yRadius:3];
                const CGFloat dash[2]={2.5,2.0};
                [p setLineDash:dash count:2 phase:0];
            }else if(idx==1){
                p=[NSBezierPath bezierPathWithRoundedRect:r xRadius:3 yRadius:3];
            }else if(idx==2){
                p=[NSBezierPath bezierPathWithRect:r];
            }else{
                p=[NSBezierPath bezierPathWithRoundedRect:r xRadius:4.5 yRadius:4.5];
            }
            p.lineWidth=1.4;
            p.lineJoinStyle=NSLineJoinStyleRound;
            [p stroke];
        }else if(isLine){
            NSBezierPath *p=[NSBezierPath bezierPath];
            p.lineWidth=1.5;
            p.lineCapStyle=NSLineCapStyleRound;
            p.lineJoinStyle=NSLineJoinStyleRound;
            if(idx==0){
                [p moveToPoint:NSMakePoint(2.5,3)];
                [p curveToPoint:NSMakePoint(17.5,11) controlPoint1:NSMakePoint(10,3) controlPoint2:NSMakePoint(10,11)];
                const CGFloat dash[2]={2.5,2.0};
                [p setLineDash:dash count:2 phase:0];
            }else if(idx==1){
                [p moveToPoint:NSMakePoint(2.5,3)];
                [p curveToPoint:NSMakePoint(17.5,11) controlPoint1:NSMakePoint(10,3) controlPoint2:NSMakePoint(10,11)];
            }else if(idx==2){
                [p moveToPoint:NSMakePoint(2.5,3)];
                [p lineToPoint:NSMakePoint(17.5,11)];
            }else{
                [p moveToPoint:NSMakePoint(2.5,3)];
                [p lineToPoint:NSMakePoint(10,3)];
                [p lineToPoint:NSMakePoint(10,11)];
                [p lineToPoint:NSMakePoint(17.5,11)];
            }
            [p stroke];
        }else if(isEnd){
            NSBezierPath *p=[NSBezierPath bezierPath];
            p.lineWidth=1.5;
            p.lineCapStyle=NSLineCapStyleRound;
            p.lineJoinStyle=NSLineJoinStyleRound;
            if(idx==0){
                [p moveToPoint:NSMakePoint(2.5,7)];
                [p lineToPoint:NSMakePoint(13.5,7)];
                const CGFloat dash[2]={2.5,2.0};
                [p setLineDash:dash count:2 phase:0];
                [p stroke];
                NSBezierPath *dot=[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(13.5,5,4,4)];
                dot.lineWidth=1.2;
                [dot stroke];
            }else if(idx==1){
                [p moveToPoint:NSMakePoint(2.5,7)];
                [p lineToPoint:NSMakePoint(17.5,7)];
                [p stroke];
            }else if(idx==2){
                [p moveToPoint:NSMakePoint(2.5,7)];
                [p lineToPoint:NSMakePoint(13.5,7)];
                [p stroke];
                [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(13,4.5,5,5)] fill];
            }else{
                [p moveToPoint:NSMakePoint(2.5,7)];
                [p lineToPoint:NSMakePoint(16.5,7)];
                [p stroke];
                NSBezierPath *head=[NSBezierPath bezierPath];
                head.lineWidth=1.5;
                head.lineCapStyle=NSLineCapStyleRound;
                head.lineJoinStyle=NSLineJoinStyleRound;
                [head moveToPoint:NSMakePoint(12.5,3.5)];
                [head lineToPoint:NSMakePoint(17,7)];
                [head lineToPoint:NSMakePoint(12.5,10.5)];
                [head stroke];
            }
        }else if(isBorder){
            if(idx==0){
                NSBezierPath *c=[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(5.5,2.5,9,9)];
                c.lineWidth=1.3;
                [c stroke];
                NSBezierPath *slash=[NSBezierPath bezierPath];
                slash.lineWidth=1.3;
                slash.lineCapStyle=NSLineCapStyleRound;
                [slash moveToPoint:NSMakePoint(6.8,3.8)];
                [slash lineToPoint:NSMakePoint(13.2,10.2)];
                [slash stroke];
            }else{
                NSBezierPath *p=[NSBezierPath bezierPath];
                p.lineCapStyle=NSLineCapStyleRound;
                [p moveToPoint:NSMakePoint(2.5,7)];
                [p lineToPoint:NSMakePoint(17.5,7)];
                if(idx==1){
                    p.lineWidth=1.6;
                }else if(idx==2){
                    p.lineWidth=1.6;
                    const CGFloat dash[2]={4.0,2.8};
                    [p setLineDash:dash count:2 phase:0];
                }else{
                    p.lineWidth=1.8;
                    const CGFloat dot[2]={0.2,3.6};
                    [p setLineDash:dot count:2 phase:0];
                }
                [p stroke];
            }
        }
        return YES;
    }];
    img.template=YES;
    return img;
}

static NSMenu *buildInspectorMenu(NSString *itemsStr, NSString *kindStr, uint64_t current, double w, id target, SEL sel) {
    if(!itemsStr.length)return nil;
    NSArray<NSString *> *parts=[itemsStr componentsSeparatedByString:@"|"];
    if(!parts.count)return nil;
    NSMenu *menu=[NSMenu new];
    menu.autoenablesItems=NO;
    if(w>0)menu.minimumWidth=w;
    for(NSUInteger i=0;i<parts.count;i++){
        NSMenuItem *mi=[menu addItemWithTitle:parts[i] action:sel keyEquivalent:@""];
        mi.target=target;
        mi.tag=(NSInteger)(i+1);
        mi.state=((uint64_t)i==current) ? NSControlStateValueOn : NSControlStateValueOff;
        NSImage *icon=inspectorMenuIcon(kindStr,i);
        if(icon)mi.image=icon;
    }
    return menu;
}

static NSString *inlineTestValue;
uint64_t lb_inspector_menu(SLICE(items), SLICE(kind), uint64_t current, double x, double y, double w, double h) {
    @autoreleasepool {
        if(!itemsLen || !surface)return 0;
        finishEdit(YES);
        NSMenu *menu=buildInspectorMenu(TXT(items), TXT(kind), current, w, surface, @selector(pickItem:));
        if(!menu)return 0;
        surface.tagValue=0;
        if([TXT(kind) isEqualToString:@"aiMode"] && [NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]){
            NSString *label=inlineTestValue;
            inlineTestValue=nil;
            NSInteger index=label.length ? [menu indexOfItemWithTitle:label] : -1;
            if(index>=0)[menu performActionForItemAtIndex:index];
            return (uint64_t)surface.tagValue;
        }
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(x, y+h+2) inView:surface];
        return (uint64_t)surface.tagValue;
    }
}

// Offer installed families at the field, with the searchable preview
// picker available for the full collection. Cancel leaves the style intact.
uint64_t lb_inspector_font(SLICE(initial), bool eastAsian, double x, double y, double w, double h) {
    @autoreleasepool {
        if(!surface)return 0;
        NSString *current=TXT(initial);
        NSArray *families=eastAsian ?
            @[@"PingFang SC",@"Songti SC",@"Kaiti SC",@"Hiragino Sans",@"Apple SD Gothic Neo"] :
            @[@"Helvetica Neue",@"Avenir Next",@"Georgia",@"Menlo",@"PingFang SC",@"Songti SC"];
        NSSet *installed=[NSSet setWithArray:NSFontManager.sharedFontManager.availableFontFamilies];
        NSMutableArray<NSString *> *values=[NSMutableArray arrayWithObject:@"Auto"];
        if(current.length && ![current isEqualToString:@"Auto"] && ![families containsObject:current])
            [values addObject:current];
        for(NSString *family in families)if([installed containsObject:family])[values addObject:family];
        NSMenu *menu=[NSMenu new];
        menu.autoenablesItems=NO;
        menu.minimumWidth=w;
        for(NSInteger i=0;i<values.count;i++){
            NSString *label=i ? values[i] : localized(@"自动",@"Auto");
            NSMenuItem *item=[menu addItemWithTitle:label action:@selector(pickItem:) keyEquivalent:@""];
            item.tag=i+1;
            item.target=surface;
            if([current isEqualToString:values[i]])item.state=NSControlStateValueOn;
        }
        [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *more=[menu addItemWithTitle:localized(@"所有字体…",@"All Fonts…") action:@selector(pickItem:) keyEquivalent:@""];
        more.tag=values.count+1;
        more.target=surface;
        surface.tagValue=0;
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(x,y+h+2) inView:surface];
        NSInteger picked=surface.tagValue;
        if(picked==more.tag)return stringResult(LimbriChooseFont(surface,NSMakeRect(x,y,w,h),TXT(initial),english) ?: @"");
        return picked>0 && picked<=values.count ? stringResult(values[picked-1]) : 0;
    }
}

// Numeric editing stays in the existing inspector slot. Track only this edit
// so an uncommitted value cannot follow the selection to a different topic.
static BOOL numberIsValid(NSString *text,NSInteger lo,NSInteger hi,BOOL automatic) {
    if(!text.length)return automatic;
    NSScanner *scan=[NSScanner scannerWithString:text];
    scan.charactersToBeSkipped=nil;
    NSInteger n;
    return [scan scanInteger:&n] && scan.isAtEnd && n>=lo && n<=hi;
}

uint64_t lb_number_input(SLICE(initial),SLICE(label),SLICE(unit),int64_t lo,int64_t hi,
                         bool automatic,double x,double y,double w) {
    @autoreleasepool {
        if(!window.isKeyWindow || !surface || w<28)return 0;
        NSString *start=TXT(initial),*suffix=TXT(unit);
        NSBox *box=[[NSBox alloc] initWithFrame:NSMakeRect(x,y,w,24)];
        box.boxType=NSBoxCustom;box.cornerRadius=7;box.contentViewMargins=NSZeroSize;
        box.fillColor=NSColor.textBackgroundColor;box.borderWidth=1;
        box.borderColor=NSColor.secondaryLabelColor;
        CGFloat trailing=suffix.length ? 22 : 3;
        NSTextField *input=[[NSTextField alloc] initWithFrame:NSMakeRect(0,0,0,0)];
        input.bordered=NO;input.bezeled=NO;input.drawsBackground=NO;
        input.focusRingType=NSFocusRingTypeNone;input.usesSingleLineMode=YES;
        input.cell.scrollable=YES;input.cell.wraps=NO;
        input.font=[NSFont systemFontOfSize:13];input.stringValue=start;
        input.accessibilityLabel=TXT(label);
        input.accessibilityHelp=[NSString stringWithFormat:@"%lld–%lld",lo,hi];
        [box addSubview:input];
        if(suffix.length){
            NSTextField *unitLabel=[NSTextField labelWithString:suffix];
            unitLabel.textColor=NSColor.secondaryLabelColor;unitLabel.font=[NSFont systemFontOfSize:11];
            unitLabel.frame=NSMakeRect(w-21,4,16,15);[box addSubview:unitLabel];
        }
        [surface addSubview:box];
        CGFloat inset=w<44 ? 2 : 5;
        CGFloat fh=ceil(input.cell.cellSize.height);
        input.frame=NSMakeRect(inset,round((NSHeight(box.contentView.bounds)-fh)/2),
                               NSWidth(box.contentView.bounds)-inset-trailing,fh);
        if(![window makeFirstResponder:input]){[box removeFromSuperview];return 0;}
        NSTextView *editor=(NSTextView *)input.currentEditor;
        [editor selectAll:nil];[window displayIfNeeded];
        NSString *accepted=nil;
        while(window.isKeyWindow && input.currentEditor==editor && editor) {
            @autoreleasepool {
                NSEvent *e=[NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture
                    inMode:NSDefaultRunLoopMode dequeue:YES];
                BOOL key=e.type==NSEventTypeKeyDown,marked=editor.hasMarkedText;
                BOOL down=e.type==NSEventTypeLeftMouseDown || e.type==NSEventTypeRightMouseDown ||
                          e.type==NSEventTypeOtherMouseDown;
                BOOL outside=down && (e.window!=window ||
                    !NSPointInRect([surface convertPoint:e.locationInWindow fromView:nil],box.frame));
                BOOL command=key && (e.modifierFlags & NSEventModifierFlagCommand);
                if(command && !marked) {
                    NSString *cmd=@{@"a":@"selectAll:",@"x":@"cut:",@"c":@"copy:",@"v":@"paste:",
                        @"z":(e.modifierFlags & NSEventModifierFlagShift) ? @"redo:" : @"undo:"}[e.charactersIgnoringModifiers.lowercaseString];
                    if(cmd){[NSApp sendAction:NSSelectorFromString(cmd) to:nil from:input];continue;}
                }
                if(key && !marked && e.keyCode==53) break;
                BOOL leave=outside || e.type==NSEventTypeScrollWheel || (command && !marked);
                BOOL confirm=key && !marked && (e.keyCode==36 || e.keyCode==76 || e.keyCode==48);
                if(leave || confirm) {
                    NSString *v=[editor.string stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                    if(leave)[NSApp postEvent:e atStart:YES];
                    if([v isEqualToString:start])break;
                    if(numberIsValid(v,lo,hi,automatic)){
                        accepted=v.length ? @(v.integerValue).stringValue : @"";break;
                    }
                    if(leave)break;
                    box.borderColor=NSColor.systemRedColor;[editor selectAll:nil];NSBeep();continue;
                }
                if(key && !marked && (e.keyCode==125 || e.keyCode==126)){
                    NSInteger step=(e.modifierFlags & NSEventModifierFlagShift) ? 10 : 1;
                    // A computed font size can be fractional, e.g. 13.5 pt.
                    double current=editor.string.doubleValue;
                    if(!isfinite(current))current=lo;
                    double target=e.keyCode==126 ? floor(current)+step : ceil(current)-step;
                    NSInteger n=(NSInteger)MAX(lo,MIN(hi,target));
                    [editor insertText:@(n).stringValue replacementRange:NSMakeRange(0,editor.string.length)];
                    [editor selectAll:nil];
                } else if(e.type!=NSEventTypeMouseMoved) {
                    [NSApp sendEvent:e];[NSApp updateWindows];
                }
                if(!editor.hasMarkedText){
                    BOOL valid=[editor.string isEqualToString:start] || numberIsValid(editor.string,lo,hi,automatic);
                    box.borderColor=valid ? NSColor.secondaryLabelColor : NSColor.systemRedColor;
                }
            }
        }
        if(input.currentEditor)[window makeFirstResponder:surface];
        [box removeFromSuperview];
        return accepted ? stringResult(accepted)+1 : 0;
    }
}

@interface InspectorInputPanel : NSPanel
@end
@implementation InspectorInputPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSEventModifierFlags mods=event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSString *ch=event.charactersIgnoringModifiers.lowercaseString;
    if(mods==NSEventModifierFlagCommand){
        if([ch isEqualToString:@"a"])return [NSApp sendAction:@selector(selectAll:) to:nil from:self];
        if([ch isEqualToString:@"c"])return [NSApp sendAction:@selector(copy:) to:nil from:self];
        if([ch isEqualToString:@"x"])return [NSApp sendAction:@selector(cut:) to:nil from:self];
        if([ch isEqualToString:@"v"])return [NSApp sendAction:@selector(paste:) to:nil from:self];
        if([ch isEqualToString:@"z"])return [NSApp sendAction:@selector(undo:) to:nil from:self];
    }else if(mods==(NSEventModifierFlagCommand|NSEventModifierFlagShift)){
        if([ch isEqualToString:@"z"])return [NSApp sendAction:@selector(redo:) to:nil from:self];
    }
    return [super performKeyEquivalent:event];
}
@end

@interface InspectorInputController : NSObject <NSTextFieldDelegate, NSWindowDelegate>
@property(strong) InspectorInputPanel *panel;
@property(strong) NSTextField *field;
@property BOOL modalRunning;
@property BOOL finished;
@property BOOL committed;
@property(copy) NSString *finalText;
@property(strong) id mouseMonitor;
@property(strong) id resignObserver;
@end
@implementation InspectorInputController
- (instancetype)initWithInitial:(NSString *)initial placeholder:(NSString *)placeholder rect:(NSRect)screenRect appearance:(NSAppearance *)appearance secure:(BOOL)secure {
    if((self=[super init])){
        _panel=[[InspectorInputPanel alloc] initWithContentRect:screenRect
            styleMask:NSWindowStyleMaskBorderless
            backing:NSBackingStoreBuffered defer:NO];
        _panel.opaque=NO;
        _panel.backgroundColor=NSColor.clearColor;
        _panel.hasShadow=YES;
        _panel.appearance=appearance;
        _panel.delegate=self;

        NSBox *box=[[NSBox alloc] initWithFrame:NSMakeRect(0,0,NSWidth(screenRect),NSHeight(screenRect))];
        box.boxType=NSBoxCustom;
        box.cornerRadius=6.0;
        box.borderWidth=1.5;
        box.fillColor=NSColor.textBackgroundColor;
        box.borderColor=NSColor.controlAccentColor;
        box.contentViewMargins=NSZeroSize;
        box.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;

        _field=secure ? [[NSSecureTextField alloc] initWithFrame:NSZeroRect] : [[NSTextField alloc] initWithFrame:NSZeroRect];
        [_field setAccessibilityLabel:placeholder];
        _field.bezeled=NO;
        _field.bordered=NO;
        _field.drawsBackground=NO;
        _field.focusRingType=NSFocusRingTypeNone;
        _field.usesSingleLineMode=YES;
        _field.cell.scrollable=YES;
        _field.cell.wraps=NO;
        _field.font=[NSFont systemFontOfSize:13];
        _field.textColor=NSColor.labelColor;
        _field.stringValue=initial ?: @"";
        _field.placeholderString=placeholder ?: @"";
        _field.delegate=self;
        CGFloat fh=ceil(_field.cell.cellSize.height);
        CGFloat fy=round((NSHeight(screenRect)-fh)/2.0);
        _field.frame=NSMakeRect(6.0, MAX(1.0, fy), MAX(20.0, NSWidth(screenRect)-12.0), fh);
        [box addSubview:_field];

        _panel.contentView=box;
        _panel.initialFirstResponder=_field;
    }
    return self;
}
- (void)cleanupObservers {
    if(_mouseMonitor){
        [NSEvent removeMonitor:_mouseMonitor];
        _mouseMonitor=nil;
    }
    if(_resignObserver){
        [NSNotificationCenter.defaultCenter removeObserver:_resignObserver];
        _resignObserver=nil;
    }
}
- (void)finishCommit:(BOOL)commit {
    if(_finished)return;
    _finished=YES;
    _committed=commit;
    if(commit){
        _finalText=[_field.currentEditor.string copy] ?: _field.stringValue ?: @"";
    }
    [self cleanupObservers];
    [_panel makeFirstResponder:nil];
    if(_modalRunning){
        [NSApp stopModalWithCode:commit ? NSModalResponseOK : NSModalResponseCancel];
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
            location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil
            subtype:0 data1:0 data2:0] atStart:NO];
    }
}
- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    if(textView.hasMarkedText)return NO;
    if(commandSelector==@selector(insertNewline:)){
        [self finishCommit:YES];
        return YES;
    }
    if(commandSelector==@selector(cancelOperation:)){
        [self finishCommit:NO];
        return YES;
    }
    return NO;
}
- (void)windowDidResignKey:(NSNotification *)notification {
    [self finishCommit:NO];
}
- (void)dealloc {
    [self cleanupObservers];
}
@end

// In an offscreen smoke run, feed the next inline editor once, then cancel.
void lb_inline_test(SLICE(value)) {
    if([NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])inlineTestValue=TXT(value);
}
static NSString *inlineField(NSString *initial,NSString *placeholder,BOOL secure,double x,double y,double w,double h,NSString *hint) {
    NSWindow *owner=settings ?: window;
    NSView *parent=settings ? settings.contentView : surface;
    if(!settings)finishEdit(YES);
    double pw=MAX(w, 48.0);
    double extra=hint.length ? 20.0 : 0.0;
    double ph=MAX(h, 26.0)+extra;
    NSRect viewRect=NSMakeRect(MAX(4,MIN(x,NSWidth(parent.bounds)-pw-4)),
        MAX(4,MIN(y,NSHeight(parent.bounds)-ph-4)),pw,ph);
    NSRect winRect=[parent convertRect:viewRect toView:nil];
    NSRect screenRect=[owner convertRectToScreen:winRect];
    NSScreen *scr=owner.screen ?: NSScreen.mainScreen;
    if(scr){
        NSRect vis=scr.visibleFrame;
        if(NSMaxX(screenRect)>NSMaxX(vis))screenRect.origin.x=NSMaxX(vis)-NSWidth(screenRect);
        if(NSMinX(screenRect)<NSMinX(vis))screenRect.origin.x=NSMinX(vis);
        if(NSMaxY(screenRect)>NSMaxY(vis))screenRect.origin.y=NSMaxY(vis)-NSHeight(screenRect);
        if(NSMinY(screenRect)<NSMinY(vis))screenRect.origin.y=NSMinY(vis);
    }

    InspectorInputController *ctrl=[[InspectorInputController alloc]
        initWithInitial:initial
        placeholder:placeholder
        rect:screenRect
        appearance:owner.appearance secure:secure];
    if(hint.length){
        // Keep the text baseline at the original anchor on a failed attempt.
        ctrl.field.frame=NSOffsetRect(ctrl.field.frame,0,extra/2);
        NSTextField *message=[NSTextField labelWithString:hint];
        message.font=[NSFont systemFontOfSize:11];
        message.textColor=NSColor.systemRedColor;
        message.frame=NSMakeRect(6,4,pw-12,16);
        [ctrl.field.superview addSubview:message];
        [ctrl.field setAccessibilityHelp:hint];
    }
    if([NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]){
        [ctrl.panel makeFirstResponder:ctrl.field];
        NSTextView *editor=(NSTextView *)ctrl.field.currentEditor;
        NSString *value=inlineTestValue;
        inlineTestValue=nil;
        if(value && !secure){
            [editor selectAll:nil];
            [editor insertText:value replacementRange:NSMakeRange(NSNotFound,0)];
        }
        [ctrl control:ctrl.field textView:editor doCommandBySelector:
            value && !secure ? @selector(insertNewline:) : @selector(cancelOperation:)];
        return ctrl.finalText;
    }
    __weak InspectorInputController *weakCtrl=ctrl;
    ctrl.mouseMonitor=[NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown|NSEventMaskRightMouseDown|NSEventMaskOtherMouseDown)
        handler:^NSEvent *(NSEvent *event) {
            InspectorInputController *c=weakCtrl;
            if(!c || c.finished)return event;
            if(event.window!=c.panel){
                [c finishCommit:NO];
                return nil;
            }
            return event;
        }];
    ctrl.resignObserver=[NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidResignActiveNotification
        object:NSApp queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            [weakCtrl finishCommit:NO];
        }];

    [owner addChildWindow:ctrl.panel ordered:NSWindowAbove];
    [ctrl.panel makeKeyAndOrderFront:nil];
    [ctrl.panel makeFirstResponder:ctrl.field];
    [ctrl.field.currentEditor selectAll:nil];

    ctrl.modalRunning=YES;
    [NSApp runModalForWindow:ctrl.panel];
    ctrl.modalRunning=NO;

    [ctrl cleanupObservers];
    [owner removeChildWindow:ctrl.panel];
    [ctrl.panel orderOut:nil];
    ctrl.panel.delegate=nil;

    if(NSApp.isActive)[owner makeKeyAndOrderFront:nil];
    [owner makeFirstResponder:parent];
    [owner displayIfNeeded];

    return ctrl.committed ? ctrl.finalText : nil;
}

uint64_t lb_inspector_input(SLICE(initial),SLICE(placeholder),SLICE(hint),double x,double y,double w,double h) {
    @autoreleasepool {
        if(!window || !surface)return 0;
        NSString *value=inlineField(TXT(initial),TXT(placeholder),NO,x,y,w,h,TXT(hint));
        return value ? stringResult(value)+1 : 0;
    }
}
bool lb_inspector_test(void) {
    @autoreleasepool {
        Surface *target=surface ?: [Surface new];
        NSInteger savedTag=target.tagValue;
        NSData *savedResult=result;

        // 1. Menu construction, checkmarks, template icons, minimum width, selection & cancel.
        if(buildInspectorMenu(@"", @"shape", 0, 120, target, @selector(pickItem:))!=nil)return false;

        NSMenu *shapeMenu=buildInspectorMenu(@"自动|圆角|矩形|胶囊|椭圆|菱形|六边形|平行四边形|梯形|八边形", @"shape", 1, 140, target, @selector(pickItem:));
        if(!shapeMenu || shapeMenu.numberOfItems!=ShapeCount || shapeMenu.minimumWidth<140)return false;
        for(NSUInteger i=0;i<ShapeCount;i++){
            NSMenuItem *mi=[shapeMenu itemAtIndex:(NSInteger)i];
            if(mi.tag!=(NSInteger)(i+1))return false;
            if(mi.state!=(i==1 ? NSControlStateValueOn : NSControlStateValueOff))return false;
            if(!mi.image || !mi.image.isTemplate)return false;
        }
        target.tagValue=0;
        if(target.tagValue!=0)return false;
        [target pickItem:[shapeMenu itemAtIndex:2]];
        if(target.tagValue!=3)return false;

        NSArray<NSString *> *iconKinds=@[@"line", @"end", @"border"];
        for(NSString *k in iconKinds){
            NSMenu *m=buildInspectorMenu(@"A|B|C|D", k, 99, 100, target, @selector(pickItem:));
            if(!m || m.numberOfItems!=4)return false;
            for(NSUInteger i=0;i<4;i++){
                NSMenuItem *mi=[m itemAtIndex:(NSInteger)i];
                if(mi.state!=NSControlStateValueOff || !mi.image || !mi.image.isTemplate)return false;
            }
        }

        NSDictionary *branchCounts=@{@"line":@6,@"end":@7,@"canvasRoute":@6,@"canvasEnd":@6,
                                      @"branchPattern":@5,@"branchWidth":@13,@"canvasWidth":@14,@"structure":@4};
        for(NSString *kind in branchCounts){
            for(NSUInteger i=0;i<[branchCounts[kind] unsignedIntegerValue];i++){
                NSImage *icon=inspectorMenuIcon(kind,i);
                if(!icon.isTemplate || !icon.TIFFRepresentation.length)return false;
            }
        }

        NSMenu *plainMenu=buildInspectorMenu(@"常规|加粗|斜体", @"other", 0, 110, target, @selector(pickItem:));
        if(!plainMenu || plainMenu.numberOfItems!=3 || [plainMenu itemAtIndex:0].state!=NSControlStateValueOn)return false;
        for(NSUInteger i=0;i<3;i++){
            if([plainMenu itemAtIndex:(NSInteger)i].image!=nil)return false;
        }

        if(!numberIsValid(@"",8,72,YES) || numberIsValid(@"",0,100,NO) ||
           !numberIsValid(@"-90",-90,90,NO) || numberIsValid(@"91",-90,90,NO) ||
           !numberIsValid(@"960",72,960,YES) || numberIsValid(@"71",72,960,YES) ||
           numberIsValid(@"13pt",8,72,YES) || numberIsValid(@"8.3",8,72,YES))return false;

        // 2. Inline input controller: IME protection, Enter commit, Esc cancel, resign-key cancel.
        NSAppearance *app=window ? window.appearance : nil;
        InspectorInputController *secret=[[InspectorInputController alloc]
            initWithInitial:@"" placeholder:@"API Key" rect:NSMakeRect(100,100,180,26) appearance:app secure:YES];
        if(![secret.field isKindOfClass:NSSecureTextField.class])return false;
        [secret finishCommit:NO];
        if(secret.committed || secret.finalText.length)return false;
        InspectorInputController *okCtrl=[[InspectorInputController alloc]
            initWithInitial:@"180" placeholder:@"宽度" rect:NSMakeRect(100,100,120,26) appearance:app secure:NO];
        if(!okCtrl.panel.canBecomeKeyWindow || okCtrl.panel.canBecomeMainWindow)return false;
        if(![okCtrl.field.stringValue isEqualToString:@"180"] ||
           ![okCtrl.field.placeholderString isEqualToString:@"宽度"] ||
           !okCtrl.field.usesSingleLineMode)return false;
        [okCtrl.panel makeFirstResponder:okCtrl.field];
        NSTextView *ed=(NSTextView *)okCtrl.field.currentEditor;
        if(!ed)return false;
        [ed selectAll:nil];
        NSRange automatic=NSMakeRange(NSNotFound,0);
        [ed setMarkedText:@"shuiyin" selectedRange:NSMakeRange(7,0) replacementRange:automatic];
        if(!ed.hasMarkedText ||
           [okCtrl control:okCtrl.field textView:ed doCommandBySelector:@selector(insertNewline:)] ||
           [okCtrl control:okCtrl.field textView:ed doCommandBySelector:@selector(cancelOperation:)] ||
           okCtrl.finished)return false;
        [ed insertText:@"水印文字" replacementRange:automatic];
        if(ed.hasMarkedText)return false;
        if(![okCtrl control:okCtrl.field textView:ed doCommandBySelector:@selector(insertNewline:)])return false;
        if(!okCtrl.finished || !okCtrl.committed || ![okCtrl.finalText isEqualToString:@"水印文字"])return false;
        uint64_t encoded=stringResult(okCtrl.finalText)+1;
        if(encoded!=13)return false; // 4 UTF-8 CJK chars (12 bytes) + 1
        [okCtrl.panel orderOut:nil];

        InspectorInputController *escCtrl=[[InspectorInputController alloc]
            initWithInitial:@"14" placeholder:@"字号" rect:NSMakeRect(100,100,90,26) appearance:app secure:NO];
        [escCtrl.panel makeFirstResponder:escCtrl.field];
        NSTextView *escEd=(NSTextView *)escCtrl.field.currentEditor;
        if(!escEd || ![escCtrl control:escCtrl.field textView:escEd doCommandBySelector:@selector(cancelOperation:)])return false;
        if(!escCtrl.finished || escCtrl.committed)return false;
        [escCtrl.panel orderOut:nil];

        InspectorInputController *blurCtrl=[[InspectorInputController alloc]
            initWithInitial:@"abc" placeholder:@"" rect:NSMakeRect(100,100,90,26) appearance:app secure:NO];
        [blurCtrl windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:blurCtrl.panel]];
        if(!blurCtrl.finished || blurCtrl.committed)return false;
        [blurCtrl.panel orderOut:nil];

        target.tagValue=savedTag;
        result=savedResult;
        return true;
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
// 0 = cancelled, 1 = saved, 2 = failed. Do not expose the key to the shared string result.
uint64_t lb_key(SLICE(endpoint),double x,double y,double w,double h) {
    @autoreleasepool {
        if(!settings)return 0;
        NSString *value=inlineField(@"",localized(@"输入 API Key",@"Enter API Key"),YES,x,y,w,h,nil);
        if(!value)return 0;
        NSDictionary *query=credential(TXT(endpoint));
        if(!value.length) {
            OSStatus status=SecItemCopyMatching((__bridge CFDictionaryRef)query,NULL);
            if(status==errSecItemNotFound)return 1;
            if(status!=errSecSuccess)return 2;
            NSAlert *confirm=[NSAlert new];
            confirm.messageText=localized(@"清除已保存的密钥？",@"Remove the saved key?");
            confirm.informativeText=TXT(endpoint);
            [confirm addButtonWithTitle:localized(@"取消",@"Cancel")];
            [confirm addButtonWithTitle:localized(@"清除",@"Remove")];
            if([confirm runModal]!=NSAlertSecondButtonReturn)return 0;
            status=SecItemDelete((__bridge CFDictionaryRef)query);
            return status==errSecSuccess || status==errSecItemNotFound ? 1 : 2;
        }
        NSDictionary *data=@{(id)kSecValueData:[value dataUsingEncoding:NSUTF8StringEncoding]};
        OSStatus status=SecItemUpdate((__bridge CFDictionaryRef)query,(__bridge CFDictionaryRef)data);
        if(status!=errSecItemNotFound)return status==errSecSuccess ? 1 : 2;
        NSMutableDictionary *item=query.mutableCopy;[item addEntriesFromDictionary:data];
        return SecItemAdd((__bridge CFDictionaryRef)item,NULL)==errSecSuccess ? 1 : 2;
    }
}
static NSURLSession *client;
static NSData *response;
static NSString *aiProgressText;
static uint64_t aiProgressToken;
static uint64_t requestToken;
static void wakeMainLoop(void) {
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}
uint64_t lb_request(SLICE(endpoint),SLICE(body)) {
    @autoreleasepool {
        requestToken++;[client invalidateAndCancel];client=nil;response=nil;aiProgressText=nil;aiProgressToken=0;
        if(!endpointLen)return 0;
        // Offline smoke tests can inspect the actual outgoing JSON. Never
        // read Keychain or contact a configured service during those tests.
        if([NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]){
            response=[NSData dataWithBytes:body length:bodyLen];
            return requestToken;
        }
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
        [req setValue:@"text/event-stream, application/json" forHTTPHeaderField:@"Accept"];
        if(secret.length){
            NSString *key=[[NSString alloc]initWithData:secret encoding:NSUTF8StringEncoding];
            if(!key || [key rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound)return 0;
            [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
        }
        const uint64_t token=requestToken;
        LBAIResponse *delegate=[LBAIResponse new];
        delegate.current=^BOOL{ return token==requestToken; };
        delegate.firstData=^{
            post((Input){.kind=27,.key=token,.count=1});wakeMainLoop();
        };
        delegate.progress=^(NSString *text){
            aiProgressText=text;aiProgressToken=token;
            post((Input){.kind=27,.key=token});wakeMainLoop();
        };
        delegate.finish=^(NSData *data,NSUInteger code){
            response=data;client=nil;
            if(!data){aiProgressText=nil;aiProgressToken=0;}
            post((Input){.kind=12,.key=token,.count=code});wakeMainLoop();
        };
        NSURLSessionConfiguration *cfg=NSURLSessionConfiguration.ephemeralSessionConfiguration;
        // Reasoning can delay the first visible token even on an active stream.
        req.timeoutInterval=90;
        cfg.timeoutIntervalForResource=180;
        cfg.HTTPCookieStorage=nil;cfg.URLCredentialStorage=nil;
        client=[NSURLSession sessionWithConfiguration:cfg delegate:delegate delegateQueue:NSOperationQueue.mainQueue];
        [[client dataTaskWithRequest:req] resume];return requestToken;
    }
}
uint64_t lb_ai_progress(uint64_t token) {
    @autoreleasepool {
        if(!token || token!=requestToken || token!=aiProgressToken || !aiProgressText.length)return 0;
        return stringResult(aiProgressText);
    }
}
uint64_t lb_response(void) {result=response;response=nil;aiProgressText=nil;aiProgressToken=0;return result.length;}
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
    static NSGraphicsContext *bitmapCtx;
    static double bitmapW, bitmapH;
    if(!bitmap || bitmapW!=width || bitmapH!=height){
        bitmap=[[NSBitmapImageRep alloc]initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSGraphicsContext *raw=[NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
        bitmapCtx=[NSGraphicsContext graphicsContextWithCGContext:raw.CGContext flipped:YES];
        bitmapW=width; bitmapH=height;
    }
    CGContextRef cg=bitmapCtx.CGContext;
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext=bitmapCtx;
    CGContextSaveGState(cg);
    CGContextTranslateCTM(cg,0,height);CGContextScaleCTM(cg,1,-1);
    drawListReplay(&nextList, cg, NO, NO, YES);
    CGContextRestoreGState(cg);
    [NSGraphicsContext restoreGraphicsState];
    drawListReset(&nextList);objc_autoreleasePoolPop(pool);pool=NULL;
    return 0;
}
void lb_log(SLICE(text)){fprintf(stderr,"%.*s\n",(int)textLen,(const char *)text);}
void lb_gutters(double left,double right,double gap,double height) {
    if(!surface)return;
    NSRect a=left>0 ? NSMakeRect(left,gap,gap,height-2*gap) : NSZeroRect;
    NSRect b=right>0 ? NSMakeRect(right,gap,gap,height-2*gap) : NSZeroRect;
    if(NSEqualRects(a,surface.leftGutter) && NSEqualRects(b,surface.rightGutter))return;
    surface.leftGutter=a;surface.rightGutter=b;
    [surface.window invalidateCursorRectsForView:surface];
}
void lb_pan_cursor(bool active) {
    if(active) [NSCursor.closedHandCursor push];
    else [NSCursor pop];
}
// Post a normal NSEvent to the hidden test window. Do not synthesize system input.
void lb_point(uint64_t phase,double x,double y,uint64_t mods) {
    NSEventType t;
    switch(phase){
        case 2: t=NSEventTypeLeftMouseDown; break;
        case 3: t=NSEventTypeLeftMouseDragged; break;
        case 4: t=NSEventTypeLeftMouseUp; break;
        case 10: t=NSEventTypeRightMouseDown; break;
        case 22: t=NSEventTypeRightMouseDragged; break;
        case 23: t=NSEventTypeRightMouseUp; break;
        default: abort();
    }
    NSEvent *e=[NSEvent mouseEventWithType:t location:[surface convertPoint:NSMakePoint(x,y) toView:nil] modifierFlags:(mods&1?NSEventModifierFlagCommand:0)|(mods&4?NSEventModifierFlagOption:0) timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil eventNumber:1 clickCount:1 pressure:1];
    switch(phase){
        case 2: [surface mouseDown:e]; break;
        case 3: [surface mouseDragged:e]; break;
        case 4: [surface mouseUp:e]; break;
        case 10: [surface rightMouseDown:e]; break;
        case 22: [surface rightMouseDragged:e]; break;
        case 23: [surface rightMouseUp:e]; break;
    }
}
uint64_t lb_asset(SLICE(name)) {
    NSString *p=[assetRoot stringByAppendingPathComponent:TXT(name)];
    return lb_read((const uint8_t *)p.UTF8String,strlen(p.UTF8String));
}

void lb_settings(bool open){
    if(!open){
        [settings orderOut:nil];[window removeChildWindow:settings];
        settings=nil;drawListMove(&frameList,&previousList);
        if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]) [window makeKeyAndOrderFront:nil];return;
    }
    drawListCopy(&previousList,&frameList);
    NSRect rect=NSMakeRect(0,0,720,536);
    settings=[[NSPanel alloc]initWithContentRect:rect styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskFullSizeContentView backing:NSBackingStoreBuffered defer:NO];
    configureTitlebar(settings,@"LimbriSettings");
    settings.title=localized(@"设置",@"Settings");settings.delegate=surface;settings.appearance=window.appearance;
    settings.contentView=[[Surface alloc]initWithFrame:rect];
    settings.movableByWindowBackground=YES;
    [settings makeFirstResponder:settings.contentView];
    [window addChildWindow:settings ordered:NSWindowAbove];
    NSRect frame=NSMakeRect(floor(NSMidX(window.frame)-NSWidth(rect)/2),
        floor(NSMidY(window.frame)-NSHeight(rect)/2),NSWidth(rect),NSHeight(rect));
    [settings setFrameOrigin:[settings constrainFrameRect:frame toScreen:window.screen].origin];
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"]) [settings makeKeyAndOrderFront:nil];
}
// Check for missing or duplicated items after rebuilding the menu bar.
bool lb_language_test(void) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])return false;
    NSMenu *file=menus[1];
    NSMenuItem *save=[file itemWithTitle:localized(@"保存",@"Save")];
    if ([menus[0] itemWithTitle:localized(@"关于 Limbri",@"About Limbri")].tag!=210 ||
        [menus[0] itemWithTitle:localized(@"更新日志",@"Release Notes")].tag!=211) return false;
    NSMenuItem *update=[menus[0] itemWithTitle:localized(@"检查更新…",@"Check for Updates…")];
    if ([NSBundle.mainBundle.bundleIdentifier isEqual:@"app.limbri.blood"] &&
        (update.tag!=209 || update.target!=surface)) return false;
    NSUInteger matches=0;
    for(NSMenuItem *item in file.itemArray)if(item.tag==257)matches++;
    return NSEqualSizes(settings.contentView.bounds.size,NSMakeSize(720,536)) &&
        [settings.title isEqual:localized(@"设置",@"Settings")] &&
        [file.title isEqual:localized(@"文件",@"File")] &&
        matches==1 && [save.keyEquivalent isEqual:@"s"] &&
        [save target]==surface && save.tag==257;
}
// Check the window's layer before any offscreen replay can populate the cache.
bool lb_icon_test(SLICE(name),double w,double h) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])return false;
    [surface.layer displayIfNeeded];
    NSSize px=[surface convertSizeToBacking:NSMakeSize(w,h)];
    uint64_t hash=fnv1a(name,nameLen);
    for(size_t s=0;s<TINT_SETS;s++)for(int i=0;i<2;i++){
        const TintedIconEntry *e=&tintedCache[s][i];
        if(e->cgImage && e->keyHash==hash &&
           CGImageGetWidth(e->cgImage)==lround(px.width) &&
           CGImageGetHeight(e->cgImage)==lround(px.height))return true;
    }
    return false;
}
// Check the real window hierarchy, including the transparent title bar. Sending
// mouse events directly to Surface cannot catch a system control stealing them.
bool lb_controls_test(double x,double y) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])return false;
    NSWindow *w=settings ?: window;
    NSView *view=settings ? settings.contentView : surface;
    [w layoutIfNeeded];
    NSView *root=w.contentView.superview;
    // Compare top-left coordinates with the first home frame on this OS.
    static NSPoint home[3];
    const NSWindowButton buttons[]={NSWindowCloseButton,NSWindowMiniaturizeButton,NSWindowZoomButton};
    for(int i=0;i<3;i++){
        NSButton *b=[w standardWindowButton:buttons[i]];
        if(!b)return false;
        NSRect r=[b convertRect:b.bounds toView:view];
        NSPoint center=NSMakePoint(NSMidX(r),NSMidY(r));
        if(!home[i].x)home[i]=center;
        if(fabs(center.x-home[i].x)>0.5 || fabs(center.y-home[i].y)>0.5 ||
           [root hitTest:[view convertPoint:center toView:root.superview]]!=b)return false;
    }
    return [root hitTest:[view convertPoint:NSMakePoint(x,y) toView:root.superview]]==view;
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
// Exercise the actual key routing and first responder in the offline UI suite.
static NSEvent *composerTestEvent(uint64_t key,BOOL repeat) {
    NSString *chars=key==53?@"\x1b":@"\r";
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:key==53?0:NSEventModifierFlagCommand timestamp:NSProcessInfo.processInfo.systemUptime
        windowNumber:window.windowNumber context:nil characters:chars charactersIgnoringModifiers:chars
        isARepeat:repeat keyCode:(unsigned short)key];
}
bool lb_composer_guard_test(void) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !composingDraft())return false;
    NSTextView *input=composer.documentView;
    NSRange automatic=NSMakeRange(NSNotFound,0);
    [input setMarkedText:@"zhong" selectedRange:NSMakeRange(5,0) replacementRange:NSMakeRange(0,input.string.length)];
    NSUInteger before=queue.count;
    if(!input.hasMarkedText || handleComposerSend(composerTestEvent(36,NO),input) || queue.count!=before)return false;
    [input insertText:@"中" replacementRange:automatic];
    before=queue.count;
    return !input.hasMarkedText && [input.string isEqualToString:@"中"] &&
        handleComposerSend(composerTestEvent(36,YES),input) &&
        handleComposerSend(composerTestEvent(76,YES),input) && queue.count==before;
}
bool lb_composer_key_test(uint64_t key) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !composingDraft())return false;
    if(key!=36 && key!=53)return false;
    NSEvent *event=composerTestEvent(key,NO);
    if(!event)return false;
    [NSApp postEvent:event atStart:YES];
    return true;
}
bool lb_composer_test(SLICE(text)) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !composer.superview)return false;
    NSTextView *editor=composer.documentView;
    [window makeFirstResponder:editor];
    if(!composingDraft())return false;
    [editor insertText:TXT(text) replacementRange:NSMakeRange(0,editor.string.length)];
    return [editor.string isEqualToString:TXT(text)];
}
static void inputTestKey(unsigned short code, NSString *chars, NSEventModifierFlags flags) {
    NSEvent *event=[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
        context:nil characters:chars charactersIgnoringModifiers:chars isARepeat:NO keyCode:code];
    [window sendEvent:event];
}

static BOOL formMarkedKeys(NSTextField *source,NSString *value) {
    NSTextView *editor=(NSTextView *)source.currentEditor;
    if(!editor || window.isVisible || window.firstResponder!=editor)return NO;
    NSRange automatic=NSMakeRange(NSNotFound,0);
    struct {unsigned short code; NSString *chars; NSEventModifierFlags flags;} keys[]={
        {36,@"\r",0},{76,@"\x03",NSEventModifierFlagNumericPad},
        {48,@"\t",0},{48,@"\x19",NSEventModifierFlagShift},{53,@"\x1b",0}
    };
    if(!composer.superview)return NO;
    [window recalculateKeyViewLoop];
    [editor selectAll:nil];
    NSUInteger before=queue.count;
    [editor setMarkedText:@"zhong" selectedRange:NSMakeRange(5,0) replacementRange:automatic];
    if(!editor.hasMarkedText || queue.count!=before)return NO;
    for(unsigned i=0;i<sizeof keys/sizeof keys[0];i++){
        inputTestKey(keys[i].code,keys[i].chars,keys[i].flags);
        if(source.currentEditor!=editor || window.firstResponder!=editor || queue.count!=before ||
           !editor.hasMarkedText || ![editor.string isEqualToString:@"zhong"]){
            NSLog(@"IME %@ key %d focus %d marked %d events %ld",source==findField?@"find":@"tag",
                  keys[i].code,window.firstResponder==editor,editor.hasMarkedText,(long)(queue.count-before));
            return NO;
        }
    }
    [editor insertText:value replacementRange:automatic];
    if(editor.hasMarkedText || ![editor.string isEqualToString:value] ||
       source.currentEditor!=editor || window.firstResponder!=editor)return NO;
    if(source==tagField)return queue.count==before;
    Input change;
    if(queue.count!=before+1)return NO;
    [queue.lastObject getValue:&change size:sizeof change];
    return change.kind==19;
}

// Share the existing smoke bindings. Plain strings still fill the field.
static BOOL formInputTest(NSTextField *source,NSString *value) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"])return NO;
    if([value isEqualToString:@"@canvas"])return !source && window.firstResponder==surface;
    NSTextView *editor=(NSTextView *)source.currentEditor;
    if(!editor || window.isVisible || window.firstResponder!=editor)return NO;
    if([value hasPrefix:@"@cancelSuffix:"]){
        if(!editor.hasMarkedText)return NO;
        NSUInteger before=queue.count;
        [editor insertText:@"" replacementRange:NSMakeRange(NSNotFound,0)];
        return !editor.hasMarkedText && queue.count==before && source.currentEditor==editor &&
               window.firstResponder==editor && [editor.string isEqualToString:[value substringFromIndex:14]];
    }
    if(editor.hasMarkedText)return NO;
    if([value hasPrefix:@"@ime:"])return formMarkedKeys(source,[value substringFromIndex:5]);

    NSUInteger before=queue.count;
    BOOL cancel=[value isEqualToString:@"@escape"];
    if(cancel)inputTestKey(53,@"\x1b",0);
    else if([value isEqualToString:@"@enter"])inputTestKey(76,@"\x03",NSEventModifierFlagNumericPad);
    else if([value isEqualToString:@"@return"])inputTestKey(36,@"\r",0);
    else if([value isEqualToString:@"@tab"]){
        NSString *previous=[editor.string copy];
        NSRange caret=NSMakeRange(previous.length,0);
        if(!NSEqualRanges(editor.selectedRange,caret))return NO;
        for(int shift=0;shift<2;shift++){
            inputTestKey(48,shift?@"\x19":@"\t",shift?NSEventModifierFlagShift:0);
            if(queue.count!=before || source.currentEditor!=editor || window.firstResponder!=editor ||
               !NSEqualRanges(editor.selectedRange,caret) || ![editor.string isEqualToString:previous]){
                NSLog(@"Tab shift %d focus %d selection %@",shift,window.firstResponder==editor,NSStringFromRange(editor.selectedRange));
                return NO;
            }
        }
        return YES;
    }else if([value isEqualToString:@"@markSuffix"]){
        [editor setMarkedText:@"zhong" selectedRange:NSMakeRange(5,0) replacementRange:NSMakeRange(NSNotFound,0)];
        return editor.hasMarkedText && queue.count==before;
    }else{
        editor.string=value;
        if(source==tagField)return [surface control:source textView:editor doCommandBySelector:@selector(insertNewline:)];
        [surface controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:source]];
        return YES;
    }
    if(queue.count!=before+1 || source.currentEditor!=editor || window.firstResponder!=editor)return NO;
    Input event;
    [queue.lastObject getValue:&event size:sizeof event];
    if(!cancel && source==tagField)return event.kind==18;
    return event.kind==6 && event.key==(cancel?53:36);
}

bool lb_find_test(SLICE(text)) {return formInputTest(findField,TXT(text));}
bool lb_tag_test(SLICE(text)) {return formInputTest(tagField,TXT(text));}
bool lb_replace_test(void) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !field)return false;
    NSTextView *editor=(NSTextView *)field.currentEditor;
    if(!editor)return false;
    [editor insertText:@"新" replacementRange:NSMakeRange(0,0)];
    [editor insertText:@"!" replacementRange:NSMakeRange(editor.string.length,0)];
    return [surface control:field textView:editor doCommandBySelector:@selector(insertNewline:)];
}
static BOOL topicMarkedKeys(NSTextView *editor) {
    NSTextField *source=field;
    NSRange automatic=NSMakeRange(NSNotFound,0);
    struct {unsigned short code; NSString *chars; NSEventModifierFlags flags;} keys[]={
        {36,@"\r",0},{76,@"\x03",NSEventModifierFlagNumericPad},
        {48,@"\t",0},{48,@"\x19",NSEventModifierFlagShift},{53,@"\x1b",0}
    };
    for(unsigned i=0;i<sizeof keys/sizeof keys[0];i++){
        [editor selectAll:nil];
        [editor setMarkedText:@"zhong" selectedRange:NSMakeRange(5,0) replacementRange:automatic];
        if(!editor.hasMarkedText)return NO;
        inputTestKey(keys[i].code,keys[i].chars,keys[i].flags);
        if(field!=source || window.firstResponder!=editor || !editor.hasMarkedText ||
           ![editor.string isEqualToString:@"zhong"]){
            NSLog(@"IME key %d flags %lu lost composition",keys[i].code,(unsigned long)keys[i].flags);
            return NO;
        }
        // Simulate the input method cancelling its marked range, then resume typing.
        [editor insertText:@"" replacementRange:automatic];
        if(editor.hasMarkedText || editor.string.length)return NO;
    }
    [editor insertText:@"abcd" replacementRange:automatic];
    [editor setSelectedRange:NSMakeRange(2,0)];
    const NSUInteger positions[]={1,2,4,0};
    const unichar arrows[]={NSLeftArrowFunctionKey,NSRightArrowFunctionKey,NSDownArrowFunctionKey,NSUpArrowFunctionKey};
    for(unsigned i=0;i<4;i++){
        inputTestKey(123+i,[NSString stringWithCharacters:&arrows[i] length:1],
                     NSEventModifierFlagNumericPad|NSEventModifierFlagFunction);
        if(window.firstResponder!=editor || field!=source ||
           !NSEqualRanges(editor.selectedRange,NSMakeRange(positions[i],0))){
            NSLog(@"IME arrow %d selection %@",123+i,NSStringFromRange(editor.selectedRange));
            return NO;
        }
    }
    [editor selectAll:nil];
    return YES;
}

bool lb_input_test(SLICE(t),bool accept) {
    if(![NSProcessInfo.processInfo.arguments containsObject:@"--smoke"] || !field)return false;
    NSTextView *editor=(NSTextView *)field.currentEditor;
    if(!editor || window.firstResponder!=editor)return false;
    // A lone Tab or Return confirms the unchanged default title.
    BOOL tab=accept && [TXT(t) isEqualToString:@"\t"];
    BOOL unchanged=tab || (accept && [TXT(t) isEqualToString:@"\r"]);
    static NSTextField *previousField;
    static NSTextView *previousEditor;
    NSUInteger start=queue.count;
    NSTextField *source=field;
    if(unchanged && !tab){
        // The next topic reuses the same window field editor.
        if(!previousField || previousField==source || previousEditor!=editor)return false;
        [surface control:previousField textView:editor doCommandBySelector:@selector(cancelOperation:)];
        [surface controlTextDidEndEditing:[NSNotification notificationWithName:NSControlTextDidEndEditingNotification
                                                                        object:previousField]];
        previousField=nil;
        previousEditor=nil;
        if(field!=source || window.firstResponder!=editor || queue.count!=start)return false;
    }
    if(!unchanged){
        if(accept && !topicMarkedKeys(editor))return false;
        NSRange automatic=NSMakeRange(NSNotFound,0);
        [editor setMarkedText:@"zhong" selectedRange:NSMakeRange(5,0) replacementRange:automatic];
        [editor setMarkedText:@"zhongwen" selectedRange:NSMakeRange(8,0) replacementRange:automatic];
        if(!editor.hasMarkedText ||
           [surface control:field textView:editor doCommandBySelector:@selector(cancelOperation:)])return false;
        [editor insertText:(accept?TXT(t):@"") replacementRange:automatic];
        if(editor.hasMarkedText || (accept && ![editor.string isEqualToString:TXT(t)]))return false;
    }
    for(NSUInteger i=start;i<queue.count;i++){
        Input ev;
        [queue[i] getValue:&ev size:sizeof ev];
        if(ev.kind==6 || ev.kind==7 || ev.kind==8 || ev.kind==14)return false;
    }
    if(tab){
        inputTestKey(48,@"\x19",NSEventModifierFlagShift);
        if(field!=source || field.currentEditor!=editor || window.firstResponder!=editor ||
           queue.count!=start)return false;
        previousField=source;previousEditor=editor;
    }
    if(accept)inputTestKey(tab?48:36,tab?@"\t":@"\r",0);
    else inputTestKey(53,@"\x1b",0);
    if(field || window.firstResponder!=surface)return false;
    // A late command from the detached field must leave the queued result intact.
    NSValue *result=queue.lastObject;
    [surface control:source textView:editor doCommandBySelector:@selector(insertTab:)];
    if(!result || queue.lastObject!=result)return false;
    Input ev;
    [result getValue:&ev size:sizeof ev];
    return ev.kind==(accept?7:8) && ev.key==(tab?48:accept?36:0);
}

#include <time.h>
uint64_t lb_cpu_us(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t) != 0) return 0;
    return (uint64_t)t.tv_sec * 1000000 + (uint64_t)t.tv_nsec / 1000;
}
