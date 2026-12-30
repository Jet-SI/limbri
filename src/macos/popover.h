#import <AppKit/AppKit.h>

// nil cancels. A confirmed empty string removes an existing value.
@interface LimbriPopover : NSViewController {
    @protected NSString *_choice;
}
@property(copy) NSString *choice;
@property BOOL multiline;
@property BOOL cancelled;
- (void)apply:(id)sender;
- (NSWindow *)auxiliaryWindow;
- (NSString *)showFrom:(NSView *)surface rect:(NSRect)rect focus:(NSView *)field;
@end

NSString *LimbriEditContent(NSView *,NSRect,NSString *,BOOL,BOOL);
NSString *LimbriChooseFont(NSView *,NSRect,NSString *,BOOL);
bool LimbriPopoverTest(void);
NSScrollView *LimbriTextArea(NSRect,NSString *,NSString *);
