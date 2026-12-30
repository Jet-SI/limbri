#import "popover.h"

@implementation LimbriPopover
@synthesize choice=_choice;
- (void)apply:(id)sender {}
- (void)cancel:(id)sender {self.cancelled=YES;}
- (NSWindow *)auxiliaryWindow {return nil;}
- (NSString *)showFrom:(NSView *)surface rect:(NSRect)rect focus:(NSView *)field {
    NSRect anchor=NSIntersectionRect(rect,surface.visibleRect);
    if(NSIsEmptyRect(anchor) || !surface.window.visible)return nil;
    self.preferredContentSize=self.view.frame.size;
    NSPopover *pop=[NSPopover new];
    pop.contentViewController=self;
    pop.appearance=surface.effectiveAppearance;
    pop.animates=NO;
    pop.behavior=NSPopoverBehaviorApplicationDefined;
    [pop showRelativeToRect:anchor ofView:surface preferredEdge:NSMidX(anchor)<NSMidX(surface.bounds) ? NSRectEdgeMaxX : NSRectEdgeMinX];
    NSWindow *sheet=self.view.window;
    if(!pop.shown || !sheet)return nil;
    [sheet makeKeyWindow];
    [sheet makeFirstResponder:field];
    // Keep the command synchronous like an inspector menu, but allow events in
    // the system colour panel. An outside click dismisses without editing the map.
    while(!self.choice && !self.cancelled && pop.shown && surface.window.visible && NSApp.active){
        @autoreleasepool {
            NSEvent *event=[NSApp nextEventMatchingMask:NSEventMaskAny
                untilDate:[NSDate dateWithTimeIntervalSinceNow:0.2] inMode:NSDefaultRunLoopMode dequeue:YES];
            if(!event)continue;
            NSWindow *panel=self.auxiliaryWindow;
            if(event.type==NSEventTypeLeftMouseDown || event.type==NSEventTypeRightMouseDown ||
               event.type==NSEventTypeOtherMouseDown || event.type==NSEventTypeScrollWheel){
                NSWindow *owner=event.window;
                while(owner && owner!=sheet && owner!=panel)owner=owner.parentWindow;
                if(!owner)break;
            }
            if(event.type==NSEventTypeKeyDown){
                // AppKit may keep the parent window key while a popover owns the editor.
                BOOL inPanel=panel && (event.window==panel || NSApp.keyWindow==panel);
                NSWindow *target=inPanel ? panel : sheet;
                NSTextView *editor=(NSTextView *)target.firstResponder;
                BOOL composing=[editor isKindOfClass:NSTextView.class] && editor.hasMarkedText;
                // The main menu routes these commands to the map instead of the field editor.
                if(event.modifierFlags & NSEventModifierFlagCommand){
                    NSString *key=event.charactersIgnoringModifiers.lowercaseString;
                    NSString *action=@{@"a":@"selectAll:",@"c":@"copy:",@"x":@"cut:",@"v":@"paste:",
                        @"z":event.modifierFlags & NSEventModifierFlagShift ? @"redo:" : @"undo:"}[key];
                    if(action){
                        SEL selector=NSSelectorFromString(action);
                        if([editor respondsToSelector:selector])[NSApp sendAction:selector to:editor from:self];
                        else if([key isEqual:@"z"]){
                            NSUndoManager *undo=target.undoManager;
                            if([editor isKindOfClass:NSTextView.class])undo=editor.undoManager;
                            if(event.modifierFlags & NSEventModifierFlagShift)[undo redo];else [undo undo];
                        }
                        continue;
                    }
                    if([key isEqual:@"w"])break;
                    if([key isEqual:@"q"]){[NSApp postEvent:event atStart:YES];break;}
                }
                if(!composing && event.keyCode==53)break;
                if(!inPanel && !composing && (event.keyCode==36 || event.keyCode==76)
                   && (!self.multiline || (event.modifierFlags & NSEventModifierFlagCommand))){
                    [self apply:nil];continue;
                }
                if(!inPanel && event.window!=sheet){[sheet sendEvent:event];continue;}
            }
            [NSApp sendEvent:event];[NSApp updateWindows];
        }
    }
    [pop close];
    if(NSApp.active)[surface.window makeKeyWindow];
    return self.choice;
}
@end

static NSButton *editorButton(LimbriPopover *editor,NSString *title,SEL action,BOOL primary) {
    NSButton *b=[NSButton buttonWithTitle:title target:editor action:action];
    b.frame=NSMakeRect(primary ? NSWidth(editor.view.bounds)-112 : 12,12,100,32);
    if(primary)b.keyEquivalent=editor.multiline ? @"" : @"\r";
    else {b.bordered=NO;b.contentTintColor=NSColor.secondaryLabelColor;}
    [editor.view addSubview:b];
    return b;
}

@interface FontPickerView : LimbriPopover <NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate>
@property(strong) NSButton *confirm;
@property(strong) NSSearchField *searchField;
@property(strong) NSTableView *tableView;
@property(strong) NSTextField *previewLabel;
@property(copy) NSArray<NSString *> *allFamilies;
@property(copy) NSArray<NSString *> *filtered;
@property(copy) NSString *selectedFamily;
@end
@implementation FontPickerView
- (instancetype)initWithInitial:(NSString *)initial english:(BOOL)english {
    if((self=[super initWithNibName:nil bundle:nil])){
        self.view=[[NSView alloc] initWithFrame:NSMakeRect(0,0,320,356)];
        _allFamilies=[[[NSFontManager sharedFontManager] availableFontFamilies]
            sortedArrayUsingSelector:@selector(localizedStandardCompare:)] ?: @[];
        _filtered=_allFamilies;
        if(initial.length && ![initial isEqualToString:@"Auto"]) _selectedFamily=initial;

        _searchField=[[NSSearchField alloc] initWithFrame:NSMakeRect(16,312,288,28)];
        _searchField.placeholderString=english ? @"Search fonts…" : @"搜索字体…";
        _searchField.delegate=self;
        [self.view addSubview:_searchField];

        NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:NSMakeRect(16,88,288,216)];
        scroll.hasVerticalScroller=YES;
        scroll.borderType=NSNoBorder;

        _tableView=[[NSTableView alloc] initWithFrame:scroll.bounds];
        _tableView.headerView=nil;
        _tableView.rowHeight=24;
        _tableView.usesAlternatingRowBackgroundColors=NO;
        _tableView.dataSource=self;
        _tableView.delegate=self;
        _tableView.target=self;
        _tableView.doubleAction=@selector(doubleClicked:);
        NSTableColumn *col=[[NSTableColumn alloc] initWithIdentifier:@"family"];
        col.width=268;
        col.resizingMask=NSTableColumnAutoresizingMask;
        [_tableView addTableColumn:col];
        scroll.documentView=_tableView;
        [self.view addSubview:scroll];

        _previewLabel=[NSTextField labelWithString:english ? @"Limbri Mind Map AaBb 123" : @"枝序思维导图 AaBb 123"];
        _previewLabel.frame=NSMakeRect(16,52,288,32);
        _previewLabel.lineBreakMode=NSLineBreakByTruncatingTail;
        _previewLabel.alignment=NSTextAlignmentCenter;
        [self.view addSubview:_previewLabel];

        _confirm=editorButton(self,english ? @"Apply" : @"应用",@selector(apply:),YES);
        editorButton(self,english ? @"Reset" : @"恢复默认",@selector(reset:),NO);
        if(_selectedFamily.length){
            NSUInteger idx=[_filtered indexOfObject:_selectedFamily];
            if(idx!=NSNotFound){
                [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:idx] byExtendingSelection:NO];
                [_tableView scrollRowToVisible:(NSInteger)idx];
            }
        }
        [self updatePreview];
    }
    return self;
}
- (void)updatePreview {
    NSFont *f=nil;
    if(_selectedFamily.length){
        f=[[NSFontManager sharedFontManager] fontWithFamily:_selectedFamily traits:0 weight:5 size:15];
        if(!f)f=[NSFont fontWithName:_selectedFamily size:15];
    }
    _previewLabel.font=f ?: [NSFont systemFontOfSize:15];
    _confirm.enabled=(_selectedFamily.length>0 && [_filtered containsObject:_selectedFamily]);
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { return (NSInteger)_filtered.count; }
- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    NSTextField *cell=[tv makeViewWithIdentifier:@"family" owner:self];
    if(!cell){
        cell=[NSTextField labelWithString:@""];
        cell.identifier=@"family";
        cell.lineBreakMode=NSLineBreakByTruncatingTail;
    }
    NSString *name=_filtered[(NSUInteger)row];
    cell.stringValue=name;
    cell.font=[NSFont systemFontOfSize:13];
    return cell;
}
- (void)tableViewSelectionDidChange:(NSNotification *)n {
    NSInteger row=_tableView.selectedRow;
    if(row>=0 && (NSUInteger)row<_filtered.count){
        _selectedFamily=_filtered[(NSUInteger)row];
        [self updatePreview];
    }
}
- (void)apply:(id)sender {
    if(_confirm.enabled)self.choice=_selectedFamily;
}
- (void)reset:(id)sender {self.choice=@"Auto";}
- (void)doubleClicked:(id)sender {
    NSInteger row=_tableView.clickedRow;
    if(row>=0 && (NSUInteger)row<_filtered.count){
        _selectedFamily=_filtered[(NSUInteger)row];
        [self apply:nil];
    }
}
- (void)controlTextDidChange:(NSNotification *)n {
    NSString *q=[_searchField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(!q.length){
        _filtered=_allFamilies;
    }else{
        NSMutableArray<NSString *> *m=[NSMutableArray array];
        for(NSString *fam in _allFamilies){
            if([fam rangeOfString:q options:NSCaseInsensitiveSearch].location!=NSNotFound) [m addObject:fam];
        }
        _filtered=m;
    }
    [_tableView deselectAll:nil];
    [_tableView reloadData];
    NSUInteger idx=_selectedFamily.length ? [_filtered indexOfObject:_selectedFamily] : NSNotFound;
    if(idx!=NSNotFound){
        [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:idx] byExtendingSelection:NO];
        [_tableView scrollRowToVisible:(NSInteger)idx];
    }else if(_filtered.count){
        [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        _selectedFamily=_filtered[0];
        [_tableView scrollRowToVisible:0];
    }else{
        _selectedFamily=nil;
    }
    [self updatePreview];
}
- (BOOL)control:(NSControl *)c textView:(NSTextView *)v doCommandBySelector:(SEL)s {
    if(v.hasMarkedText)return NO;
    if(s==@selector(moveDown:) && _filtered.count){
        NSInteger next=MIN((NSInteger)_filtered.count-1, _tableView.selectedRow+1);
        [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)next] byExtendingSelection:NO];
        [_tableView scrollRowToVisible:next];
        return YES;
    }
    if(s==@selector(moveUp:) && _filtered.count){
        NSInteger prev=MAX(0, _tableView.selectedRow-1);
        [_tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)prev] byExtendingSelection:NO];
        [_tableView scrollRowToVisible:prev];
        return YES;
    }
    if(s==@selector(insertNewline:)){
        [self apply:nil];
        return YES;
    }
    return NO;
}
@end


NSString *LimbriChooseFont(NSView *surface,NSRect rect,NSString *initial,BOOL english) {
    FontPickerView *font=[[FontPickerView alloc] initWithInitial:initial english:english];
    return [font showFrom:surface rect:rect focus:font.searchField];
}

@interface DraftTextView : NSTextView
@property(strong) NSUndoManager *draftUndo;
@end
@implementation DraftTextView
- (NSUndoManager *)undoManager {
    if(!_draftUndo)_draftUndo=[NSUndoManager new];
    return _draftUndo;
}
@end

// Both note editing and the sidebar composer accept plain text, including IME input.
NSScrollView *LimbriTextArea(NSRect frame,NSString *text,NSString *label) {
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:frame];
    scroll.hasVerticalScroller=YES;
    scroll.autohidesScrollers=YES;
    scroll.drawsBackground=NO;
    NSTextView *body=[[DraftTextView alloc] initWithFrame:(NSRect){NSZeroPoint,scroll.contentSize}];
    body.richText=NO;
    body.importsGraphics=NO;
    body.allowsUndo=YES;
    body.automaticQuoteSubstitutionEnabled=NO;
    body.automaticDashSubstitutionEnabled=NO;
    body.automaticTextReplacementEnabled=NO;
    body.drawsBackground=NO;
    body.font=[NSFont systemFontOfSize:13];
    body.textContainerInset=NSMakeSize(4,8);
    body.minSize=NSMakeSize(0,NSHeight(frame));
    body.maxSize=NSMakeSize(CGFLOAT_MAX,CGFLOAT_MAX);
    body.verticallyResizable=YES;
    body.horizontallyResizable=NO;
    body.autoresizingMask=NSViewWidthSizable;
    body.textContainer.widthTracksTextView=YES;
    body.string=text;
    [body setAccessibilityLabel:label];
    scroll.documentView=body;
    return scroll;
}

@interface ContentEditor : LimbriPopover
@property(strong) NSTextField *link;
@property(strong) NSTextView *note;
@end
@implementation ContentEditor
- (instancetype)initWithValue:(NSString *)value link:(BOOL)link english:(BOOL)english {
    if(!(self=[super initWithNibName:nil bundle:nil]))return nil;
    self.multiline=!link;
    CGFloat height=link ? 128 : 248;
    self.view=[[NSView alloc] initWithFrame:NSMakeRect(0,0,328,height)];
    NSString *title=link ? (english ? @"Link" : @"链接") : (english ? @"Note" : @"备注");
    NSTextField *heading=[NSTextField labelWithString:title];
    heading.font=[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    heading.frame=NSMakeRect(16,height-36,224,20);
    [self.view addSubview:heading];
    if(link){
        _link=[[NSTextField alloc] initWithFrame:NSMakeRect(16,48,296,28)];
        _link.usesSingleLineMode=YES;_link.cell.scrollable=YES;
        _link.placeholderString=@"https://";_link.stringValue=value;
        [_link setAccessibilityLabel:title];
        [self.view addSubview:_link];
        if(value.length){
            NSButton *open=editorButton(self,english ? @"Open ↗" : @"打开 ↗",@selector(openLink:),NO);
            open.frame=NSMakeRect(238,height-38,80,24);
            editorButton(self,english ? @"Remove" : @"移除链接",@selector(removeLink:),NO);
        }
    }else{
        NSScrollView *scroll=LimbriTextArea(NSMakeRect(16,48,296,156),value,title);
        scroll.drawsBackground=YES;
        scroll.backgroundColor=NSColor.textBackgroundColor;
        scroll.wantsLayer=YES;scroll.layer.cornerRadius=8;scroll.layer.masksToBounds=YES;
        _note=scroll.documentView;
        [self.view addSubview:scroll];
    }
    if(!link || !value.length)editorButton(self,english ? @"Cancel" : @"取消",@selector(cancel:),NO);
    editorButton(self,link ? (english ? @"Done" : @"完成") : (english ? @"Done  ⌘↩" : @"完成  ⌘↩"),@selector(apply:),YES);
    return self;
}
- (NSString *)linkText {
    return [(_link.currentEditor.string ?: _link.stringValue) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
- (void)apply:(id)sender {self.choice=_link ? self.linkText : _note.string;}
- (void)removeLink:(id)sender {self.choice=@"";}
- (void)openLink:(id)sender {
    NSURL *url=[NSURL URLWithString:self.linkText];
    if(url.host.length && [@[@"http",@"https"] containsObject:url.scheme.lowercaseString]){
        [NSWorkspace.sharedWorkspace openURL:url];
    }else{[_link selectText:nil];NSBeep();}
}
@end
NSString *LimbriEditContent(NSView *surface,NSRect rect,NSString *value,BOOL link,BOOL english) {
    ContentEditor *content=[[ContentEditor alloc] initWithValue:value link:link english:english];
    return [content showFrom:surface rect:rect focus:link ? (NSView *)content.link : content.note];
}

bool LimbriPopoverTest(void) {
    @autoreleasepool {
        ContentEditor *note=[[ContentEditor alloc] initWithValue:@"一\n二" link:NO english:NO];
        [note apply:nil];
        if(![note.choice isEqual:@"一\n二"])return false;
        ContentEditor *link=[[ContentEditor alloc] initWithValue:@" https://example.org/ " link:YES english:YES];
        [link apply:nil];
        if(![link.choice isEqual:@"https://example.org/"])return false;
        [link removeLink:nil];
        if(![link.choice isEqual:@""])return false;
        FontPickerView *font=[[FontPickerView alloc] initWithInitial:@"Auto" english:NO];
        if(!font.allFamilies.count || font.confirm.enabled)return false;
        font.searchField.stringValue=@"missing family f64c0fb0";
        [font controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:font.searchField]];
        if(font.confirm.enabled || font.selectedFamily.length)return false;
        font.searchField.stringValue=font.allFamilies.firstObject;
        [font controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:font.searchField]];
        return font.confirm.enabled && font.tableView.selectedRow==0 &&
            [font.selectedFamily isEqualToString:font.allFamilies.firstObject];
    }
}
