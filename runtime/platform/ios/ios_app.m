/*
 * The iOS host (compiled with -fobjc-arc, runtime/build.py TARGET=ios).
 *
 * The app ships no game. The player puts the data folders made by the build workflow (dev/ios/build_ge2rb.py) into the
 * app's Documents folder (Files app > On My iPhone > GE2RB): any folder named "ge2rb-data..." there is merged into
 * Documents/ge2rb, files that came in pieces (.partNNN) are joined, and the result is checked against the manifests.
 */
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "imedlg.h"
#include "ios_app.h"

static NSString *docsDir(void) { return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject; }
/* which game this app is: the build script's Info.plist keys (NativDataPrefix, NativAppTitle); an app without them is GE2RB's */
static NSString *appPrefix(void) { NSString *v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NativDataPrefix"]; return v.length ? v : @"ge2rb"; }
static NSString *appTitle(void) { NSString *v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NativAppTitle"]; return v.length ? v : @"GOD EATER 2 RAGE BURST — Nativ (PCSE00789)"; }
static NSString *appFolder(void) { NSString *v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]; return v.length ? v : @"GE2RB"; }
static NSString *dataDir(void) { return [docsDir() stringByAppendingPathComponent:appPrefix()]; }
static NSString *inData(NSString *p) { return [dataDir() stringByAppendingPathComponent:p]; }
static NSString *readText(NSString *p) { return [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil]; }

/* ---- preparing the data ---- */
static BOOL mergeTree(NSString *src, NSString *dst, NSString **err) {
	NSFileManager *fm = NSFileManager.defaultManager;
	BOOL srcDir = NO, dstDir = NO;
	if (![fm fileExistsAtPath:src isDirectory:&srcDir]) return YES;
	BOOL have = [fm fileExistsAtPath:dst isDirectory:&dstDir];
	NSError *e = nil;
	if (srcDir && have && dstDir) {
		for (NSString *n in [fm contentsOfDirectoryAtPath:src error:nil])
			if (!mergeTree([src stringByAppendingPathComponent:n], [dst stringByAppendingPathComponent:n], err)) return NO;
		[fm removeItemAtPath:src error:nil];
		return YES;
	}
	if (have) [fm removeItemAtPath:dst error:nil];
	if (![fm moveItemAtPath:src toPath:dst error:&e]) { if (err) *err = e.localizedDescription; return NO; }
	return YES;
}

/* split.tsv lines: path <tab> parts <tab> part size. Resumable: parts are appended in order and deleted one by one;
 * a part that still exists has not been (completely) appended, so the joined file is cut back to where it begins */
static BOOL joinOne(NSString *rel, int parts, unsigned long long partSize, NSString **err, void (^say)(NSString *)) {
	NSFileManager *fm = NSFileManager.defaultManager;
	NSString *final = inData(rel), *tmp = [final stringByAppendingString:@".joining"];
	int first = -1;
	for (int i = 0; i < parts; i++) if ([fm fileExistsAtPath:[final stringByAppendingFormat:@".part%03d", i]]) { first = i; break; }
	if (first < 0) {
		if ([fm fileExistsAtPath:tmp]) [fm moveItemAtPath:tmp toPath:final error:nil];
		return YES;
	}
	for (int i = first; i < parts; i++) if (![fm fileExistsAtPath:[final stringByAppendingFormat:@".part%03d", i]]) {
		if (err) *err = [NSString stringWithFormat:@"%@ ยังขาดชิ้นที่ %d/%d", rel, i + 1, parts];
		return NO;
	}
	if (first > 0 && [fm attributesOfItemAtPath:tmp error:nil].fileSize < first * partSize) {   /* (the earlier pieces were never joined: their zips are missing) */
		if (err) *err = [NSString stringWithFormat:@"%@ ยังขาดชิ้นต้นๆ: แตก zip %@-data-game ให้ครบทุกอัน", rel, appPrefix()];
		return NO;
	}
	FILE *out = fopen(tmp.fileSystemRepresentation, first == 0 ? "wb" : "r+b");
	if (!out) { if (err) *err = [@"เปิดไฟล์ชั่วคราวไม่ได้: " stringByAppendingString:rel]; return NO; }
	if (ftruncate(fileno(out), (off_t)(first * partSize)) || fseeko(out, (off_t)(first * partSize), SEEK_SET)) { fclose(out); if (err) *err = @"จัดตำแหน่งไฟล์ไม่ได้"; return NO; }
	size_t cap = 4u << 20; char *buf = malloc(cap); BOOL ok = buf != NULL;
	for (int i = first; ok && i < parts; i++) {
		NSString *p = [final stringByAppendingFormat:@".part%03d", i];
		say([NSString stringWithFormat:@"กำลังต่อไฟล์ %@ (%d/%d)", rel.lastPathComponent, i + 1, parts]);
		FILE *in = fopen(p.fileSystemRepresentation, "rb");
		if (!in) { ok = NO; break; }
		size_t n;
		while ((n = fread(buf, 1, cap, in)) > 0) if (fwrite(buf, 1, n, out) != n) { ok = NO; break; }
		if (ferror(in)) ok = NO;
		fclose(in);
		if (ok && (fflush(out) || fsync(fileno(out)))) ok = NO;
		if (ok) [fm removeItemAtPath:p error:nil];
	}
	free(buf);
	if (fclose(out)) ok = NO;
	if (!ok) { if (err) *err = [NSString stringWithFormat:@"ต่อไฟล์ %@ ไม่สำเร็จ (พื้นที่ว่างพอหรือไม่)", rel]; return NO; }
	[fm removeItemAtPath:final error:nil];
	return [fm moveItemAtPath:tmp toPath:final error:nil];
}

static NSArray<NSArray<NSString *> *> *tsvRows(NSString *name) {
	NSMutableArray *rows = [NSMutableArray array];
	for (NSString *l in [readText(inData(name)) componentsSeparatedByString:@"\n"]) if (l.length) [rows addObject:[l componentsSeparatedByString:@"\t"]];
	return rows;
}

static NSString *prepareData(void (^say)(NSString *)) {
	NSFileManager *fm = NSFileManager.defaultManager;
	[fm createDirectoryAtPath:dataDir() withIntermediateDirectories:YES attributes:nil error:nil];
	NSString *err = nil;
	NSMutableArray *found = [NSMutableArray array];
	for (NSString *n in [fm contentsOfDirectoryAtPath:docsDir() error:nil]) {
		BOOL d = NO; NSString *p = [docsDir() stringByAppendingPathComponent:n];
		if ([n hasPrefix:[appPrefix() stringByAppendingString:@"-data"]] && [fm fileExistsAtPath:p isDirectory:&d] && d) [found addObject:n];
	}
	[found sortUsingSelector:@selector(localizedStandardCompare:)];
	for (NSString *n in found) {
		say([@"กำลังรวม " stringByAppendingString:n]);
		if (!mergeTree([docsDir() stringByAppendingPathComponent:n], dataDir(), &err)) return err;
	}
	for (NSArray<NSString *> *r in tsvRows(@"split.tsv")) {
		if (r.count < 3) continue;
		if (!joinOne(r[0], r[1].intValue, strtoull(r[2].UTF8String, 0, 10), &err, say)) return err;
	}
	return nil;
}

/* nil when the game can start, else what is missing */
static NSString *checkData(void) {
	NSFileManager *fm = NSFileManager.defaultManager;
	if (!readText(inData(@"launch.txt"))) return [NSString stringWithFormat:@"ยังไม่มีข้อมูล core (%@-data-core)", appPrefix()];
	NSString *built = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NativBuildID"];
	NSString *have = [readText(inData(@"build_id.txt")) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
	if (![built isEqualToString:have]) return [NSString stringWithFormat:@"ข้อมูล core ไม่ตรงกับแอปรุ่นนี้: ใส่ %@-data-core.zip จาก build เดียวกับ IPA", appPrefix()];
	NSArray *rows = tsvRows(@"manifest.tsv");
	if (!rows.count) return @"ไม่มี manifest.tsv";
	int missing = 0; NSString *first = nil;
	for (NSArray<NSString *> *r in rows) {
		if (r.count < 2) continue;
		NSDictionary *a = [fm attributesOfItemAtPath:inData(r[1]) error:nil];
		if (!a || a.fileSize != strtoull(r[0].UTF8String, 0, 10)) { missing++; if (!first) first = r[1]; }
	}
	if (missing) return [NSString stringWithFormat:@"ไฟล์เกมยังขาดหรือไม่ครบ %d ไฟล์ เช่น %@", missing, first];
	return nil;
}

static BOOL canReserveGuestMemory(void) {
	void *p = mmap(0, 1ull << 32, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
	if (p == MAP_FAILED) return NO;
	munmap(p, 1ull << 32);
	return YES;
}

/* ---- the launcher ---- */
@interface NativLauncher : UIViewController <UIDocumentPickerDelegate>
@property(nonatomic) BOOL play;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, strong) UIButton *playButton;
@property(nonatomic, strong) UIStackView *stack;
@property(nonatomic, strong) UISwitch *importLog;
@property(nonatomic) BOOL busy;
@end

@implementation NativLauncher
- (UIButton *)button:(NSString *)title action:(SEL)sel {
	UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
	[b setTitle:title forState:UIControlStateNormal];
	b.titleLabel.font = [UIFont boldSystemFontOfSize:18];
	b.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1];
	b.layer.cornerRadius = 10;
	[b.heightAnchor constraintEqualToConstant:44].active = YES;
	[b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
	[self.stack addArrangedSubview:b];
	return b;
}
- (void)viewDidLoad {
	[super viewDidLoad];
	self.view.backgroundColor = UIColor.blackColor;
	UIScrollView *scroll = [UIScrollView new];
	scroll.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:scroll];
	self.stack = [UIStackView new];
	self.stack.axis = UILayoutConstraintAxisVertical; self.stack.spacing = 10;
	self.stack.translatesAutoresizingMaskIntoConstraints = NO;
	[scroll addSubview:self.stack];
	UILayoutGuide *g = self.view.safeAreaLayoutGuide;
	[NSLayoutConstraint activateConstraints:@[
		[scroll.topAnchor constraintEqualToAnchor:g.topAnchor], [scroll.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
		[scroll.leadingAnchor constraintEqualToAnchor:g.leadingAnchor], [scroll.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
		[self.stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:12],
		[self.stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-12],
		[self.stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:24],
		[self.stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-48]]];
	UILabel *t = [UILabel new];
	t.text = appTitle(); t.textColor = UIColor.whiteColor;
	t.font = [UIFont boldSystemFontOfSize:20]; t.numberOfLines = 0;
	[self.stack addArrangedSubview:t];
	self.status = [UILabel new];
	self.status.textColor = [UIColor colorWithWhite:0.85 alpha:1]; self.status.numberOfLines = 0; self.status.font = [UIFont systemFontOfSize:14];
	[self.stack addArrangedSubview:self.status];
	self.playButton = [self button:@"▶  เล่นเกม" action:@selector(onPlay)];
	[self button:@"ตรวจ / รวมไฟล์ข้อมูลอีกครั้ง" action:@selector(refresh)];
	[self button:[NSString stringWithFormat:@"นำเข้าโฟลเดอร์ %@-data…", appPrefix()] action:@selector(onImport)];
	[self button:@"แชร์ session.log" action:@selector(onShareLog)];
	UIStackView *row = [UIStackView new]; row.spacing = 12;
	UILabel *l = [UILabel new]; l.text = @"บันทึก log การเรียกระบบ (ใช้ตอนหาบั๊ก, ช้าลง)"; l.textColor = UIColor.whiteColor; l.font = [UIFont systemFontOfSize:14]; l.numberOfLines = 0;
	self.importLog = [UISwitch new]; self.importLog.on = [NSUserDefaults.standardUserDefaults boolForKey:@"importLog"];
	[row addArrangedSubview:l]; [row addArrangedSubview:self.importLog];
	[self.stack addArrangedSubview:row];
}
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated]; [self refresh]; }
- (void)refresh {
	if (self.busy) return;
	self.busy = YES; self.playButton.enabled = NO;
	self.status.text = @"กำลังตรวจไฟล์…";
	UIApplication.sharedApplication.idleTimerDisabled = YES;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		void (^say)(NSString *) = ^(NSString *s) { dispatch_async(dispatch_get_main_queue(), ^{ self.status.text = s; }); };
		NSString *err = prepareData(say);
		if (!err) err = checkData();
		if (!err && !canReserveGuestMemory()) err = @"ระบบไม่ยอมให้จองหน่วยความจำ 4 GB: ต้องติดตั้งด้วยวิธีที่คง entitlement extended-virtual-addressing ไว้ (เช่น TrollStore)";
		dispatch_async(dispatch_get_main_queue(), ^{
			self.busy = NO; self.playButton.enabled = err == nil; self.playButton.alpha = err ? 0.4 : 1;
			self.status.text = err ? [NSString stringWithFormat:@"%@\n\nวิธีใส่ข้อมูล: แตก zip ในแอป ไฟล์ แล้วย้ายโฟลเดอร์ %@-data-… ทั้งหมดไปไว้ที่ บน iPhone ของฉัน > %@ จากนั้นกด ตรวจ / รวมไฟล์", err, appPrefix(), appFolder()] : @"ไฟล์ครบ พร้อมเล่น\nในเกม: แตะจอเพื่อแสดงปุ่ม, ปุ่มกลมตรงกลางล่างคือเมนู";
		});
	});
}
- (void)onPlay {
	[NSUserDefaults.standardUserDefaults setBool:self.importLog.on forKey:@"importLog"];
	self.play = YES;
}
- (void)onImport {
	if (self.busy) return;
	UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder]];
	p.delegate = self;
	[self presentViewController:p animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
	NSURL *u = urls.firstObject; if (!u) return;
	self.busy = YES; self.playButton.enabled = NO; self.status.text = @"กำลังคัดลอก…";
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		BOOL scoped = [u startAccessingSecurityScopedResource];
		NSString *name = u.lastPathComponent;
		NSString *dp = [appPrefix() stringByAppendingString:@"-data"];
		if (![name hasPrefix:dp]) name = [[dp stringByAppendingString:@"-"] stringByAppendingString:name];
		NSString *dst = [docsDir() stringByAppendingPathComponent:name];
		NSError *e = nil;
		if (![u.path isEqualToString:dst]) { [NSFileManager.defaultManager removeItemAtPath:dst error:nil]; [NSFileManager.defaultManager copyItemAtPath:u.path toPath:dst error:&e]; }
		if (scoped) [u stopAccessingSecurityScopedResource];
		dispatch_async(dispatch_get_main_queue(), ^{
			self.busy = NO;
			if (e) self.status.text = e.localizedDescription; else [self refresh];
		});
	});
}
- (void)onShareLog {
	NSMutableArray *items = [NSMutableArray array];
	for (NSString *n in @[@"session.log", @"session.prev.log", @"gaps.json", @"missed_functions.txt"])
		if ([NSFileManager.defaultManager fileExistsAtPath:inData(n)]) [items addObject:[NSURL fileURLWithPath:inData(n)]];
	if (!items.count) { self.status.text = @"ยังไม่มี log"; return; }
	UIActivityViewController *a = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
	a.popoverPresentationController.sourceView = self.view;
	[self presentViewController:a animated:YES completion:nil];
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)prefersStatusBarHidden { return YES; }
@end

/* launch.txt (pipeline/apk.py launch_text): "arg <value>" / "env <NAME>=<value>"; $FILES and $DATA: the data folder */
static void applyLaunch(int *argc, char ***argv, BOOL importLog) {
	static char *av[32]; int n = 0;
	av[n++] = strdup([[@"nativ-" stringByAppendingString:appPrefix()] UTF8String]);
	for (NSString *line in [readText(inData(@"launch.txt")) componentsSeparatedByString:@"\n"]) {
		if (line.length < 5) continue;
		NSString *v = [[[line substringFromIndex:4] stringByReplacingOccurrencesOfString:@"$FILES" withString:dataDir()] stringByReplacingOccurrencesOfString:@"$DATA" withString:dataDir()];
		if ([line hasPrefix:@"arg "]) { if (n < 31) av[n++] = strdup(v.UTF8String); }
		else if ([line hasPrefix:@"env "]) {
			NSRange eq = [v rangeOfString:@"="];
			if (eq.location == NSNotFound || eq.location == 0) continue;
			NSString *key = [v substringToIndex:eq.location];
			if (!importLog && [key isEqualToString:@"RECOMP_LOG_IMPORTS"]) continue;
			setenv(key.UTF8String, [v substringFromIndex:eq.location + 1].UTF8String, 1);
		}
	}
	av[n] = NULL; *argc = n; *argv = av;
}

void nativ_ios_start(int *argc, char ***argv) {
	@autoreleasepool {
		UIWindow *window = nil;
		for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
			if ([s isKindOfClass:UIWindowScene.class]) { window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)s]; break; }
		if (!window) window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
		NativLauncher *vc = [NativLauncher new];
		window.rootViewController = vc;
		window.windowLevel = UIWindowLevelNormal + 1;
		[window makeKeyAndVisible];
		while (!vc.play) @autoreleasepool { [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]]; }
		if (chdir(dataDir().fileSystemRepresentation)) perror("chdir");
		rename("session.log", "session.prev.log");
		if (freopen("session.log", "w", stderr)) { setvbuf(stderr, 0, _IOLBF, 0); dup2(fileno(stderr), 1); }
		applyLaunch(argc, argv, vc.importLog.on);
		window.hidden = YES;
		window.rootViewController = nil;
	}
}

/* ---- the game's text entry: the system keyboard (any layout the player has), answered through imedlg ---- */
static UIAlertController *ime_alert;
static UIViewController *topController(void) {
	UIWindow *key = nil;
	for (UIWindow *w in UIApplication.sharedApplication.windows) if (!w.hidden && (w.isKeyWindow || !key)) key = w;
	UIViewController *v = key.rootViewController;
	while (v.presentedViewController && !v.presentedViewController.isBeingDismissed) v = v.presentedViewController;
	return v;
}
int nativ_ios_ime_show(const char *title, const char *text, uint32_t max_chars) {
	UIViewController *top = topController();
	if (!top || top == ime_alert || (ime_alert && ime_alert.presentingViewController)) return 0;
	NSString *t = title && *title ? [NSString stringWithUTF8String:title] : @"ป้อนข้อความ";
	NSString *msg = max_chars ? [NSString stringWithFormat:@"สูงสุด %u ตัวอักษร", max_chars] : nil;
	UIAlertController *a = [UIAlertController alertControllerWithTitle:t ?: @"" message:msg preferredStyle:UIAlertControllerStyleAlert];
	NSString *initial = text ? [NSString stringWithUTF8String:text] : @"";
	[a addTextFieldWithConfigurationHandler:^(UITextField *f) { f.text = initial; f.autocorrectionType = UITextAutocorrectionTypeNo; f.clearButtonMode = UITextFieldViewModeAlways; }];
	__weak UIAlertController *weak = a;
	[a addAction:[UIAlertAction actionWithTitle:@"ยกเลิก" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { ime_alert = nil; imedlg_answer(0, ""); }]];
	UIAlertAction *ok = [UIAlertAction actionWithTitle:@"ตกลง" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
		NSString *s = weak.textFields.firstObject.text ?: @"";
		const char *u = s.UTF8String ?: "";
		char out[IMEDLG_TEXT_MAX]; size_t k = 0, chars = 0;
		for (const unsigned char *p = (const unsigned char *)u; *p;) {   /* whole characters, up to the game's limit */
			size_t l = *p < 0x80 ? 1 : (*p & 0xE0) == 0xC0 ? 2 : (*p & 0xF0) == 0xE0 ? 3 : 4;
			size_t units = l == 4 ? 2 : 1;   /* the game counts UTF-16 units */
			if ((max_chars && chars + units > max_chars) || k + l + 1 > sizeof out) break;
			memcpy(out + k, p, l); k += l; p += l; chars += units;
		}
		out[k] = 0; ime_alert = nil; imedlg_answer(1, out);
	}];
	[a addAction:ok]; a.preferredAction = ok;
	ime_alert = a;
	[top presentViewController:a animated:YES completion:nil];
	return 1;
}
void nativ_ios_ime_hide(void) {
	if (!ime_alert) return;
	[ime_alert dismissViewControllerAnimated:NO completion:nil];
	ime_alert = nil;
}
