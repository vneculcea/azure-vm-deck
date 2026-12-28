#import "RDPView.h"
#import <QuartzCore/QuartzCore.h>
#include <pthread.h>
#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/disp.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/graphics.h>
#include <freerdp/scancode.h>
#include <freerdp/error.h>
#include <winpr/input.h>
#include <winpr/synch.h>
#include <winpr/user.h>

@implementation RDPConfig
@end

@class RDPConn;
typedef struct { rdpClientContext common; void *conn; } DeckContext;
typedef struct { rdpPointer base; void *cursor; } DeckPointer;

@interface RDPConn : NSObject {
@public
    rdpContext *ctx;
    pthread_mutex_t lock;       // guards the frame buffer and ctx lifetime
    HANDLE wake;
    NSMutableArray<dispatch_block_t> *work;
    CliprdrClientContext *clip;
    DispClientContext *disp;
    BOOL clipReady, paintQueued, live, stopping;
    CFTimeInterval lastDrop;    // see reconnect:
    int drops;
    UINT32 requestedFormat;
    NSInteger ownChange;        // pasteboard change made by this session, not to be sent back
    CGFloat scale;
}
@property(weak) RDPView *view;
@property RDPConfig *config;
- (void)enqueue:(dispatch_block_t)b;
@end

@interface RDPView ()
@property RDPConn *conn;
- (void)conn:(RDPConn *)c state:(RDPState)s message:(NSString *)m auth:(BOOL)a;
- (void)conn:(RDPConn *)c cursor:(NSCursor *)cur;
- (void)refresh:(RDPConn *)c;
- (void)pushResize;
@end

static RDPConn *C(rdpContext *c) { return (__bridge RDPConn *)((DeckContext *)c)->conn; }
static NSString *S(const char *s) { return s ? ([NSString stringWithUTF8String:s] ?: @"") : @""; }

// Runs on the main run loop, not the main queue, so a modal alert here doesn't stall other sessions.
static void onMainWait(void (^b)(dispatch_block_t done)) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ b(^{ dispatch_semaphore_signal(sem); }); });
    CFRunLoopWakeUp(CFRunLoopGetMain());
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
}

#pragma mark - Painting

static BOOL deck_begin_paint(rdpContext *c) {
    if (!c->gdi || !c->gdi->primary) return FALSE;
    c->gdi->primary->hdc->hwnd->invalid->null = TRUE;
    c->gdi->primary->hdc->hwnd->ninvalid = 0;
    return TRUE;
}
static BOOL deck_end_paint(rdpContext *c) {
    if (!c->gdi || !c->gdi->primary) return FALSE;
    if (c->gdi->primary->hdc->hwnd->invalid->null) return TRUE;
    RDPConn *k = C(c);
    @synchronized(k) { if (k->paintQueued) return TRUE; k->paintQueued = YES; }
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized(k) { k->paintQueued = NO; }
        [k.view refresh:k];
    });
    return TRUE;
}
static BOOL deck_resize(rdpContext *c) {
    RDPConn *k = C(c);
    pthread_mutex_lock(&k->lock);
    BOOL ok = gdi_resize(c->gdi, freerdp_settings_get_uint32(c->settings, FreeRDP_DesktopWidth), freerdp_settings_get_uint32(c->settings, FreeRDP_DesktopHeight));
    pthread_mutex_unlock(&k->lock);
    return ok;
}

#pragma mark - Pointer

static BOOL ptr_new(rdpContext *c, rdpPointer *p) {
    if (p->width == 0 || p->height == 0 || p->width > 512 || p->height > 512) return FALSE;
    RDPConn *k = C(c);
    size_t stride = p->width * 4;
    NSMutableData *d = [NSMutableData dataWithLength:stride * p->height];
    if (!freerdp_image_copy_from_pointer_data(d.mutableBytes, PIXEL_FORMAT_RGBA32, (UINT32)stride, 0, 0, p->width, p->height, p->xorMaskData, p->lengthXorMask,
                                              p->andMaskData, p->lengthAndMask, p->xorBpp, &c->gdi->palette)) return FALSE;
    CGDataProviderRef dp = CGDataProviderCreateWithCFData((__bridge CFDataRef)d);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGImageRef img = CGImageCreate(p->width, p->height, 8, 32, stride, cs, (CGBitmapInfo)kCGImageAlphaLast, dp, NULL, NO, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs); CGDataProviderRelease(dp);
    if (!img) return FALSE;
    CGFloat f = k->scale;
    NSImage *ni = [[NSImage alloc] initWithCGImage:img size:NSMakeSize(p->width / f, p->height / f)];
    CGImageRelease(img);
    ((DeckPointer *)p)->cursor = (void *)CFBridgingRetain([[NSCursor alloc] initWithImage:ni hotSpot:NSMakePoint(p->xPos / f, p->yPos / f)]);
    return TRUE;
}
static void ptr_free(rdpContext *c, rdpPointer *p) {
    DeckPointer *d = (DeckPointer *)p;
    if (d->cursor) { CFRelease(d->cursor); d->cursor = NULL; }
}
static void set_cursor(rdpContext *c, NSCursor *cur) {
    RDPConn *k = C(c);
    dispatch_async(dispatch_get_main_queue(), ^{ [k.view conn:k cursor:cur]; });
}
static BOOL ptr_set(rdpContext *c, rdpPointer *p) {
    DeckPointer *d = (DeckPointer *)p;
    if (d->cursor) set_cursor(c, (__bridge NSCursor *)d->cursor);
    return TRUE;
}
static BOOL ptr_null(rdpContext *c) {
    static NSCursor *blank; static dispatch_once_t once;
    dispatch_once(&once, ^{ blank = [[NSCursor alloc] initWithImage:[[NSImage alloc] initWithSize:NSMakeSize(1, 1)] hotSpot:NSZeroPoint]; });
    set_cursor(c, blank); return TRUE;
}
static BOOL ptr_default(rdpContext *c) { set_cursor(c, NSCursor.arrowCursor); return TRUE; }
static BOOL ptr_pos(rdpContext *c, UINT32 x, UINT32 y) { return TRUE; }

#pragma mark - Clipboard (text)

static UINT clip_announce(RDPConn *k) {
    if (!k->clip) return CHANNEL_RC_OK;
    __block BOOL has = NO;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    has = [pb availableTypeFromArray:@[ NSPasteboardTypeString ]] != nil && pb.changeCount != k->ownChange;
    CLIPRDR_FORMAT f = { 0 };
    f.formatId = CF_UNICODETEXT;
    CLIPRDR_FORMAT_LIST l = { 0 };
    l.common.msgType = CB_FORMAT_LIST;
    l.numFormats = has ? 1 : 0;
    l.formats = &f;
    return k->clip->ClientFormatList(k->clip, &l);
}
static UINT clip_ready(CliprdrClientContext *cl, const CLIPRDR_MONITOR_READY *r) {
    RDPConn *k = (__bridge RDPConn *)cl->custom;
    CLIPRDR_GENERAL_CAPABILITY_SET g = { 0 };
    g.capabilitySetType = CB_CAPSTYPE_GENERAL; g.capabilitySetLength = 12;
    g.version = CB_CAPS_VERSION_2; g.generalFlags = CB_USE_LONG_FORMAT_NAMES;
    CLIPRDR_CAPABILITIES caps = { 0 };
    caps.cCapabilitiesSets = 1; caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&g;
    UINT rc = cl->ClientCapabilities(cl, &caps);
    if (rc != CHANNEL_RC_OK) return rc;
    k->clipReady = YES;
    return clip_announce(k);
}
static UINT clip_caps(CliprdrClientContext *cl, const CLIPRDR_CAPABILITIES *c) { return CHANNEL_RC_OK; }
static UINT clip_server_list(CliprdrClientContext *cl, const CLIPRDR_FORMAT_LIST *l) {
    RDPConn *k = (__bridge RDPConn *)cl->custom;
    CLIPRDR_FORMAT_LIST_RESPONSE r = { 0 };
    r.common.msgType = CB_FORMAT_LIST_RESPONSE; r.common.msgFlags = CB_RESPONSE_OK;
    UINT rc = cl->ClientFormatListResponse(cl, &r);
    if (rc != CHANNEL_RC_OK) return rc;
    for (UINT32 i = 0; i < l->numFormats; i++) {
        if (l->formats[i].formatId != CF_UNICODETEXT) continue;
        CLIPRDR_FORMAT_DATA_REQUEST q = { 0 };
        q.common.msgType = CB_FORMAT_DATA_REQUEST; q.requestedFormatId = CF_UNICODETEXT;
        k->requestedFormat = CF_UNICODETEXT;
        return cl->ClientFormatDataRequest(cl, &q);
    }
    return CHANNEL_RC_OK;
}
static UINT clip_list_resp(CliprdrClientContext *cl, const CLIPRDR_FORMAT_LIST_RESPONSE *r) { return CHANNEL_RC_OK; }
static UINT clip_data_req(CliprdrClientContext *cl, const CLIPRDR_FORMAT_DATA_REQUEST *q) {
    CLIPRDR_FORMAT_DATA_RESPONSE r = { 0 };
    r.common.msgType = CB_FORMAT_DATA_RESPONSE;
    NSString *t = q->requestedFormatId == CF_UNICODETEXT ? [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString] : nil;
    NSMutableData *d = nil;
    if (t) {
        t = [[t stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"] stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
        d = [[t dataUsingEncoding:NSUTF16LittleEndianStringEncoding] mutableCopy];
        [d increaseLengthBy:2];
    }
    r.common.msgFlags = d ? CB_RESPONSE_OK : CB_RESPONSE_FAIL;
    r.common.dataLen = (UINT32)d.length; r.requestedFormatData = d.bytes;
    return cl->ClientFormatDataResponse(cl, &r);
}
static UINT clip_data_resp(CliprdrClientContext *cl, const CLIPRDR_FORMAT_DATA_RESPONSE *r) {
    RDPConn *k = (__bridge RDPConn *)cl->custom;
    if ((r->common.msgFlags & CB_RESPONSE_FAIL) || !r->requestedFormatData || k->requestedFormat != CF_UNICODETEXT) return CHANNEL_RC_OK;
    NSUInteger n = r->common.dataLen & ~1u;
    const UINT16 *w = (const UINT16 *)r->requestedFormatData;
    NSUInteger chars = 0; while (chars < n / 2 && w[chars]) chars++;
    NSString *t = [[NSString alloc] initWithBytes:w length:chars * 2 encoding:NSUTF16LittleEndianStringEncoding];
    if (!t) return CHANNEL_RC_OK;
    t = [t stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        if ([[pb stringForType:NSPasteboardTypeString] isEqualToString:t]) return;
        [pb clearContents]; [pb setString:t forType:NSPasteboardTypeString];
        k->ownChange = pb.changeCount;
    });
    return CHANNEL_RC_OK;
}

#pragma mark - Channels

static void ch_connected(void *context, const ChannelConnectedEventArgs *e) {
    RDPConn *k = C((rdpContext *)context);
    if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        CliprdrClientContext *cl = (CliprdrClientContext *)e->pInterface;
        cl->custom = (__bridge void *)k;
        cl->MonitorReady = clip_ready; cl->ServerCapabilities = clip_caps;
        cl->ServerFormatList = clip_server_list; cl->ServerFormatListResponse = clip_list_resp;
        cl->ServerFormatDataRequest = clip_data_req; cl->ServerFormatDataResponse = clip_data_resp;
        k->clip = cl;
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        k->disp = (DispClientContext *)e->pInterface;
        dispatch_async(dispatch_get_main_queue(), ^{ [k.view pushResize]; });
    } else freerdp_client_OnChannelConnectedEventHandler(context, e);
}
static void ch_disconnected(void *context, const ChannelDisconnectedEventArgs *e) {
    RDPConn *k = C((rdpContext *)context);
    if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) { k->clip = NULL; k->clipReady = NO; }
    else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) k->disp = NULL;
    else freerdp_client_OnChannelDisconnectedEventHandler(context, e);
}

#pragma mark - Connection callbacks

static BOOL deck_pre_connect(freerdp *i) {
    rdpUpdate *u = i->context->update;
    u->BeginPaint = deck_begin_paint; u->EndPaint = deck_end_paint; u->DesktopResize = deck_resize;
    PubSub_SubscribeChannelConnected(i->context->pubSub, ch_connected);
    PubSub_SubscribeChannelDisconnected(i->context->pubSub, ch_disconnected);
    return TRUE;
}
static BOOL deck_post_connect(freerdp *i) {
    RDPConn *k = C(i->context);
    pthread_mutex_lock(&k->lock);
    BOOL ok = gdi_init(i, PIXEL_FORMAT_BGRX32);
    k->live = ok;
    pthread_mutex_unlock(&k->lock);
    if (!ok) return FALSE;
    // gdi_init installs its own paint handlers' defaults; keep ours
    i->context->update->BeginPaint = deck_begin_paint; i->context->update->EndPaint = deck_end_paint; i->context->update->DesktopResize = deck_resize;
    rdpPointer p = { 0 };
    p.size = sizeof(DeckPointer); p.New = ptr_new; p.Free = ptr_free; p.Set = ptr_set; p.SetNull = ptr_null; p.SetDefault = ptr_default; p.SetPosition = ptr_pos;
    graphics_register_pointer(i->context->graphics, &p);
    return TRUE;
}
static void deck_post_disconnect(freerdp *i) {
    RDPConn *k = C(i->context);
    PubSub_UnsubscribeChannelConnected(i->context->pubSub, ch_connected);
    PubSub_UnsubscribeChannelDisconnected(i->context->pubSub, ch_disconnected);
    pthread_mutex_lock(&k->lock);
    k->live = NO; k->clip = NULL; k->disp = NULL; k->clipReady = NO;
    gdi_free(i);
    pthread_mutex_unlock(&k->lock);
}
static BOOL deck_auth(freerdp *i, char **u, char **p, char **d, rdp_auth_reason reason) {
    return u && p && *u && *p;   // credentials are collected before connecting
}
static DWORD ask_cert(freerdp *i, const char *subject, const char *issuer, const char *fp) {
    RDPConn *k = C(i->context);
    __block BOOL ok = NO;
    NSString *a = S(fp), *b = S(subject), *c = S(issuer);
    onMainWait(^(dispatch_block_t done) {
        RDPView *v = k.view;
        if (!v || !v.delegate || v.conn != k) { done(); return; }
        [v.delegate rdpView:v verifyCertificate:a subject:b issuer:c reply:^(BOOL yes) { ok = yes; done(); }];
    });
    return ok ? 2 : 0;   // 2 = this session only; the app keeps its own list of trusted certificates
}
static DWORD deck_cert(freerdp *i, const char *h, UINT16 port, const char *cn, const char *subj, const char *iss, const char *fp, DWORD flags) { return ask_cert(i, subj, iss, fp); }
static DWORD deck_cert_changed(freerdp *i, const char *h, UINT16 port, const char *cn, const char *subj, const char *iss, const char *fp, const char *os, const char *oi, const char *of, DWORD flags) { return ask_cert(i, subj, iss, fp); }

static BOOL deck_token(freerdp *i, AccessTokenType type, char **token, size_t count, ...) {
    *token = NULL;
    if (type != ACCESS_TOKEN_TYPE_AAD || count < 2) return FALSE;
    va_list ap; va_start(ap, count);
    const char *scope = va_arg(ap, const char *), *cnf = va_arg(ap, const char *);
    va_end(ap);
    RDPConn *k = C(i->context);
    rdpClientContext *cc = (rdpClientContext *)i->context;
    char *req = freerdp_client_get_aad_url(cc, FREERDP_CLIENT_AAD_AUTH_REQUEST, scope);
    if (!req) return FALSE;
    NSURL *url = [NSURL URLWithString:S(req)];
    free(req);
    if (!url) return FALSE;
    __block NSString *redirect = nil;
    onMainWait(^(dispatch_block_t done) {
        RDPView *v = k.view;
        if (!v || !v.delegate || v.conn != k) { done(); return; }
        [v.delegate rdpView:v signInAtURL:url reply:^(NSString *r) { redirect = r; done(); }];
    });
    if (!redirect || k->stopping) return FALSE;
    const char *r = redirect.UTF8String;
    char *code = freerdp_client_extract_aad_code(cc, r, strlen(r));
    if (!code) return FALSE;
    char *treq = freerdp_client_get_aad_url(cc, FREERDP_CLIENT_AAD_TOKEN_REQUEST, scope, code, cnf);
    free(code);
    if (!treq) return FALSE;
    BOOL ok = client_common_get_access_token(i, treq, token);
    free(treq);
    return ok && *token;
}

static BOOL client_new(freerdp *i, rdpContext *c) {
    i->PreConnect = deck_pre_connect; i->PostConnect = deck_post_connect; i->PostDisconnect = deck_post_disconnect;
    i->AuthenticateEx = deck_auth; i->VerifyCertificateEx = deck_cert; i->VerifyChangedCertificateEx = deck_cert_changed;
    i->GetAccessToken = deck_token;
    return TRUE;
}
static void client_free(freerdp *i, rdpContext *c) {}
static BOOL global_init(void) { return TRUE; }
static void global_uninit(void) {}

#pragma mark - Connection thread

@implementation RDPConn
- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutexattr_t a; pthread_mutexattr_init(&a); pthread_mutexattr_settype(&a, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_init(&lock, &a); pthread_mutexattr_destroy(&a);
        wake = CreateEvent(NULL, TRUE, FALSE, NULL);
        work = [NSMutableArray new];
        ownChange = -1; scale = 1;
    }
    return self;
}
- (void)dealloc { CloseHandle(wake); pthread_mutex_destroy(&lock); }
- (void)enqueue:(dispatch_block_t)b { @synchronized(work) { [work addObject:b]; } SetEvent(wake); }
- (void)drain {
    NSArray *a;
    @synchronized(work) { a = [work copy]; [work removeAllObjects]; ResetEvent(wake); }
    for (dispatch_block_t b in a) b();
}
- (void)stop {
    pthread_mutex_lock(&lock);
    stopping = YES;
    if (ctx) freerdp_abort_connect_context(ctx);
    pthread_mutex_unlock(&lock);
    SetEvent(wake);
}
- (BOOL)configureWidth:(UINT32)w height:(UINT32)h {
    rdpSettings *s = ctx->settings;
    RDPConfig *c = self.config;
    BOOL entra = c.entraDeviceName.length > 0;
    UINT32 pct = (UINT32)lround(scale * 100);
#define STR(k, v) if (!freerdp_settings_set_string(s, k, v)) return NO
#define U32(k, v) if (!freerdp_settings_set_uint32(s, k, v)) return NO
#define BOO(k, v) if (!freerdp_settings_set_bool(s, k, v)) return NO
    STR(FreeRDP_ServerHostname, c.host.UTF8String);
    U32(FreeRDP_ServerPort, (UINT32)c.port);
    if (c.username.length) STR(FreeRDP_Username, c.username.UTF8String);
    if (c.domain.length) STR(FreeRDP_Domain, c.domain.UTF8String);
    if (c.password) STR(FreeRDP_Password, c.password.UTF8String);
    STR(FreeRDP_ClientHostname, "AzureVmDeck");
    U32(FreeRDP_DesktopWidth, w); U32(FreeRDP_DesktopHeight, h); U32(FreeRDP_ColorDepth, 32);
    U32(FreeRDP_DesktopScaleFactor, pct); U32(FreeRDP_DeviceScaleFactor, pct >= 200 ? 180 : pct >= 150 ? 140 : 100);
    BOO(FreeRDP_SoftwareGdi, TRUE);
    BOO(FreeRDP_NlaSecurity, !entra); BOO(FreeRDP_TlsSecurity, TRUE); BOO(FreeRDP_RdpSecurity, FALSE); BOO(FreeRDP_ExtSecurity, FALSE);
    BOO(FreeRDP_AadSecurity, entra);
    if (entra) { STR(FreeRDP_AadServerHostname, c.entraDeviceName.UTF8String); BOO(FreeRDP_TlsSecurity, FALSE); }
    BOO(FreeRDP_SupportGraphicsPipeline, TRUE); BOO(FreeRDP_SupportDynamicChannels, TRUE);
    BOO(FreeRDP_GfxH264, TRUE); BOO(FreeRDP_GfxAVC444, TRUE); BOO(FreeRDP_GfxAVC444v2, TRUE);   // decoded in hardware (VideoToolbox)
    BOO(FreeRDP_GfxProgressive, TRUE); BOO(FreeRDP_RemoteFxCodec, TRUE);
    BOO(FreeRDP_NetworkAutoDetect, TRUE); U32(FreeRDP_ConnectionType, CONNECTION_TYPE_AUTODETECT);
    BOO(FreeRDP_AllowFontSmoothing, TRUE); BOO(FreeRDP_DisableWallpaper, FALSE); BOO(FreeRDP_DisableThemes, FALSE);
    BOO(FreeRDP_SupportDisplayControl, TRUE); BOO(FreeRDP_DynamicResolutionUpdate, TRUE);
    BOO(FreeRDP_RedirectClipboard, TRUE); BOO(FreeRDP_AudioPlayback, TRUE); BOO(FreeRDP_AudioCapture, FALSE);
    BOO(FreeRDP_UnicodeInput, TRUE);
    BOO(FreeRDP_AutoReconnectionEnabled, TRUE); U32(FreeRDP_AutoReconnectMaxRetries, 5);
    U32(FreeRDP_TcpConnectTimeout, 15000);
#undef STR
#undef U32
#undef BOO
    return YES;
}
- (void)post:(RDPState)st msg:(NSString *)m auth:(BOOL)a {
    dispatch_async(dispatch_get_main_queue(), ^{ [self.view conn:self state:st message:m auth:a]; });
}
- (void)runWidth:(UINT32)w height:(UINT32)h {
    @autoreleasepool {
        RDP_CLIENT_ENTRY_POINTS e = { 0 };
        e.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1); e.Version = RDP_CLIENT_INTERFACE_VERSION;
        e.GlobalInit = global_init; e.GlobalUninit = global_uninit; e.ContextSize = sizeof(DeckContext);
        e.ClientNew = client_new; e.ClientFree = client_free;
        rdpContext *c = freerdp_client_context_new(&e);
        if (!c) { [self post:RDPStateDisconnected msg:@"The Remote Desktop engine could not start." auth:NO]; return; }
        ((DeckContext *)c)->conn = (__bridge void *)self;
        pthread_mutex_lock(&lock); ctx = c; pthread_mutex_unlock(&lock);
        NSString *msg = nil; BOOL auth = NO;
        if (![self configureWidth:w height:h]) msg = @"The connection settings were rejected.";
        else if (stopping) msg = @"closed";
        else if (!freerdp_connect(c->instance)) {
            UINT32 err = freerdp_get_last_error(c);
            msg = [self describe:err auth:&auth];
        } else {
            [self post:RDPStateConnected msg:@"Connected" auth:NO];
            [self loop];
            UINT32 info = freerdp_error_info(c->instance);
            if (stopping) msg = @"closed";
            else if (info) msg = S(freerdp_get_error_info_string(info));
            else { UINT32 err = freerdp_get_last_error(c); msg = err ? [self describe:err auth:&auth] : @"The session ended."; }
            freerdp_disconnect(c->instance);
        }
        pthread_mutex_lock(&lock); ctx = NULL; live = NO; pthread_mutex_unlock(&lock);
        freerdp_client_context_free(c);
        @synchronized(work) { [work removeAllObjects]; }
        [self post:RDPStateDisconnected msg:msg ?: @"The session ended." auth:auth];
    }
}
- (NSString *)describe:(UINT32)err auth:(BOOL *)auth {
    switch (err) {
        case FREERDP_ERROR_CONNECT_LOGON_FAILURE: case FREERDP_ERROR_CONNECT_WRONG_PASSWORD: case FREERDP_ERROR_AUTHENTICATION_FAILED:
            *auth = YES; return self.config.entraDeviceName ? @"Entra ID sign-in was refused by the VM." : @"Sign-in failed. Check the username and password.";
        case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED: case FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED: case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
            *auth = YES; return @"The password has expired or must be changed.";
        case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT: return @"The account is locked out.";
        case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED: return @"The account is disabled.";
        case FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION: return @"The account isn't allowed to sign in this way.";
        case FREERDP_ERROR_CONNECT_CANCELLED: return @"The connection was cancelled.";
        case FREERDP_ERROR_CONNECT_FAILED: case FREERDP_ERROR_CONNECT_TRANSPORT_FAILED: return @"The computer didn't answer, or it closed the connection.";
        case FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED: return @"The computer doesn't accept this sign-in method.";
        case FREERDP_ERROR_DNS_NAME_NOT_FOUND: case FREERDP_ERROR_DNS_ERROR: return @"The address could not be found.";
        case FREERDP_ERROR_TLS_CONNECT_FAILED: return @"The secure connection failed, or its certificate wasn't accepted.";
        default: return err ? S(freerdp_get_last_error_string(err)) : @"The connection failed.";
    }
}
/// Reconnects after a network drop. Drops that keep coming get longer pauses, then the session ends.
- (BOOL)reconnect:(rdpContext *)c {
    CFTimeInterval now = CACurrentMediaTime();
    drops = now - lastDrop < 30 ? drops + 1 : 1;
    lastDrop = now;
    if (drops > 4) return NO;
    [self post:RDPStateConnecting msg:@"Connection lost. Reconnecting..." auth:NO];
    for (int i = 0; i < (drops - 1) * 20 && !stopping; i++) usleep(100000);
    if (stopping || !client_auto_reconnect(c->instance) || stopping) return NO;
    [self post:RDPStateConnected msg:@"Connected" auth:NO];
    return YES;
}
- (void)loop {
    rdpContext *c = ctx;
    while (!stopping && !freerdp_shall_disconnect_context(c)) {
        @autoreleasepool {
            HANDLE ev[64]; ev[0] = wake;
            DWORD n = freerdp_get_event_handles(c, &ev[1], 63);
            if (!n) break;
            DWORD rc = WaitForMultipleObjects(n + 1, ev, FALSE, INFINITE);
            if (rc == WAIT_FAILED) break;
            [self drain];
            if (stopping) break;
            if (!freerdp_check_event_handles(c)) {
                if (stopping || freerdp_error_info(c->instance) || ![self reconnect:c]) break;
            }
        }
    }
}
@end

uint32_t PCScanCode(unsigned short macKeyCode) {
    DWORD vk = GetVirtualKeyCodeFromKeycode(macKeyCode, WINPR_KEYCODE_TYPE_APPLE);
    return GetVirtualScanCodeFromVirtualKeyCode(vk, WINPR_KBD_TYPE_IBM_ENHANCED);
}

#pragma mark - View

@implementation RDPView {
    NSTrackingArea *_track;
    NSCursor *_cursor;
    NSEventModifierFlags _mods;
    BOOL _cmdDown, _cmdUsed;
    NSTimer *_pbTimer, *_resizeTimer;
    NSInteger _pbCount;
    CGFloat _wheelY, _wheelX;
}
- (instancetype)initWithFrame:(NSRect)f {
    if ((self = [super initWithFrame:f])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
        self.layer.contentsGravity = kCAGravityResizeAspect;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawNever;
        _cursor = NSCursor.arrowCursor; _pbCount = -1;
    }
    return self;
}
- (void)dealloc { [_conn stop]; [_pbTimer invalidate]; [_resizeTimer invalidate]; }
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)isOpaque { return YES; }

- (CGFloat)pixelScale { return self.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor ?: 1; }
- (void)pixelWidth:(UINT32 *)w height:(UINT32 *)h {
    CGFloat s = [self pixelScale];
    *w = (UINT32)MIN(8192, MAX(640, self.bounds.size.width * s)) & ~3u;
    *h = (UINT32)MIN(8192, MAX(480, self.bounds.size.height * s)) & ~3u;
}

- (void)connect:(RDPConfig *)config {
    [_conn stop];
    RDPConn *c = [RDPConn new];
    c.view = self; c.config = config; c->scale = [self pixelScale];
    self.conn = c;
    _state = RDPStateConnecting;
    UINT32 w, h; [self pixelWidth:&w height:&h];
    [self.delegate rdpView:self stateChanged:RDPStateConnecting message:@"Connecting..." authFailed:NO];
    NSThread *t = [[NSThread alloc] initWithBlock:^{ [c runWidth:w height:h]; }];
    t.name = @"RDP session"; t.stackSize = 4 << 20; [t start];
}
- (void)disconnect {
    if (_state == RDPStateConnecting || _state == RDPStateConnected) [_conn stop];
}
- (void)conn:(RDPConn *)c state:(RDPState)s message:(NSString *)m auth:(BOOL)a {
    if (c != self.conn) return;
    _state = s;
    [_pbTimer invalidate]; _pbTimer = nil;
    if (s == RDPStateConnected) {
        __weak RDPView *me = self;
        _pbCount = NSPasteboard.generalPasteboard.changeCount;
        _pbTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { [me checkPasteboard]; }];
        [self syncLocks];
    } else if (s == RDPStateDisconnected) { [self conn:c cursor:NSCursor.arrowCursor]; _mods = 0; _cmdDown = NO; }
    [self.delegate rdpView:self stateChanged:s message:m authFailed:a];
}
- (void)checkPasteboard {
    NSInteger n = NSPasteboard.generalPasteboard.changeCount;
    if (n == _pbCount) return;
    _pbCount = n;
    RDPConn *c = self.conn;
    if (n == c->ownChange) return;
    [c enqueue:^{ if (c->clipReady) clip_announce(c); }];
}

#pragma mark Drawing

- (CGImageRef)copyFrame:(RDPConn *)c CF_RETURNS_RETAINED {
    if (!c) return NULL;
    CGImageRef img = NULL;
    pthread_mutex_lock(&c->lock);
    if (c->live && c->ctx && c->ctx->gdi && c->ctx->gdi->primary_buffer) {
        rdpGdi *g = c->ctx->gdi;
        CFDataRef d = CFDataCreate(NULL, g->primary_buffer, (CFIndex)g->stride * g->height);
        CGDataProviderRef p = CGDataProviderCreateWithCFData(d);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        img = CGImageCreate(g->width, g->height, 8, 32, g->stride, cs, kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst, p, NULL, NO, kCGRenderingIntentDefault);
        CGColorSpaceRelease(cs); CGDataProviderRelease(p); CFRelease(d);
    }
    pthread_mutex_unlock(&c->lock);
    return img;
}
- (void)refresh:(RDPConn *)c {
    if (c != self.conn || !self.window || self.isHiddenOrHasHiddenAncestor) return;
    CGImageRef i = [self copyFrame:c];
    if (!i) return;
    _remoteSize = NSMakeSize(CGImageGetWidth(i), CGImageGetHeight(i));
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    self.layer.contents = (__bridge id)i;
    [CATransaction commit];
    CGImageRelease(i);
}
- (NSImage *)snapshot {
    CGImageRef i = [self copyFrame:self.conn];
    if (!i) return nil;
    _remoteSize = NSMakeSize(CGImageGetWidth(i), CGImageGetHeight(i));
    NSImage *n = [[NSImage alloc] initWithCGImage:i size:NSZeroSize];
    CGImageRelease(i);
    return n;
}

#pragma mark Size

- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; [self scheduleResize]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; if (self.window) { [self refresh:self.conn]; [self scheduleResize]; } }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self scheduleResize]; }
- (void)scheduleResize {
    [_resizeTimer invalidate];
    __weak RDPView *me = self;
    _resizeTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:NO block:^(NSTimer *t) { [me pushResize]; }];
}
- (void)pushResize {
    RDPConn *c = self.conn;
    if (_state != RDPStateConnected || !self.window || self.bounds.size.width < 50) return;
    UINT32 w, h; [self pixelWidth:&w height:&h];
    if (_remoteSize.width == w && _remoteSize.height == h) return;
    UINT32 pct = (UINT32)lround([self pixelScale] * 100);
    c->scale = [self pixelScale];
    [c enqueue:^{
        if (!c->disp || !c->disp->SendMonitorLayout) return;
        DISPLAY_CONTROL_MONITOR_LAYOUT l = { 0 };
        l.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY; l.Width = w; l.Height = h;
        l.PhysicalWidth = w / 8; l.PhysicalHeight = h / 8; l.Orientation = ORIENTATION_LANDSCAPE;
        l.DesktopScaleFactor = pct; l.DeviceScaleFactor = pct >= 200 ? 180 : pct >= 150 ? 140 : 100;
        c->disp->SendMonitorLayout(c->disp, 1, &l);
    }];
}

#pragma mark Mouse

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_track) [self removeTrackingArea:_track];
    _track = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingCursorUpdate | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil];
    [self addTrackingArea:_track];
}
- (void)resetCursorRects { [self addCursorRect:self.bounds cursor:_cursor]; }
- (void)cursorUpdate:(NSEvent *)e { [_cursor set]; }
- (void)conn:(RDPConn *)c cursor:(NSCursor *)cur {
    if (c != self.conn) return;
    _cursor = cur;
    [self.window invalidateCursorRectsForView:self];
}
- (BOOL)map:(NSEvent *)e x:(UINT16 *)x y:(UINT16 *)y {
    if (_remoteSize.width < 1 || self.bounds.size.width < 1) return NO;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    CGFloat f = MIN(self.bounds.size.width / _remoteSize.width, self.bounds.size.height / _remoteSize.height);
    CGFloat ox = (self.bounds.size.width - _remoteSize.width * f) / 2, oy = (self.bounds.size.height - _remoteSize.height * f) / 2;
    *x = (UINT16)MAX(0, MIN(_remoteSize.width - 1, (p.x - ox) / f));
    *y = (UINT16)MAX(0, MIN(_remoteSize.height - 1, (p.y - oy) / f));
    return YES;
}
- (void)mouse:(NSEvent *)e flags:(UINT16)f {
    UINT16 x, y;
    if (_state != RDPStateConnected || ![self map:e x:&x y:&y]) return;
    RDPConn *c = self.conn;
    [c enqueue:^{ freerdp_input_send_mouse_event(c->ctx->input, f, x, y); }];
}
- (void)mouseMoved:(NSEvent *)e { [self mouse:e flags:PTR_FLAGS_MOVE]; }
- (void)mouseDragged:(NSEvent *)e { [self mouse:e flags:PTR_FLAGS_MOVE]; }
- (void)rightMouseDragged:(NSEvent *)e { [self mouse:e flags:PTR_FLAGS_MOVE]; }
- (void)otherMouseDragged:(NSEvent *)e { [self mouse:e flags:PTR_FLAGS_MOVE]; }
- (void)mouseDown:(NSEvent *)e { [self.window makeFirstResponder:self]; [self mouse:e flags:PTR_FLAGS_DOWN | PTR_FLAGS_BUTTON1]; }
- (void)mouseUp:(NSEvent *)e { [self mouse:e flags:PTR_FLAGS_BUTTON1]; }
- (void)rightMouseDown:(NSEvent *)e { [self.window makeFirstResponder:self]; [self mouse:e flags:PTR_FLAGS_DOWN | PTR_FLAGS_BUTTON2]; }
- (void)rightMouseUp:(NSEvent *)e { [self mouse:e flags:PTR_FLAGS_BUTTON2]; }
- (void)otherMouseDown:(NSEvent *)e { if (e.buttonNumber == 2) [self mouse:e flags:PTR_FLAGS_DOWN | PTR_FLAGS_BUTTON3]; }
- (void)otherMouseUp:(NSEvent *)e { if (e.buttonNumber == 2) [self mouse:e flags:PTR_FLAGS_BUTTON3]; }
- (void)wheel:(CGFloat *)acc delta:(CGFloat)d base:(UINT16)base event:(NSEvent *)e {
    *acc += d;
    int step = (int)*acc;
    if (!step) return;
    *acc -= step;
    step = MAX(-255, MIN(255, step));
    UINT16 f = base | (step < 0 ? (PTR_FLAGS_WHEEL_NEGATIVE | ((0x100 + step) & 0xFF)) : step);
    [self mouse:e flags:f];
}
- (void)scrollWheel:(NSEvent *)e {
    CGFloat k = e.hasPreciseScrollingDeltas ? 3 : 40;
    [self wheel:&_wheelY delta:e.scrollingDeltaY * k base:PTR_FLAGS_WHEEL event:e];
    [self wheel:&_wheelX delta:-e.scrollingDeltaX * k base:PTR_FLAGS_HWHEEL event:e];
}

#pragma mark Keyboard

- (void)scancode:(DWORD)sc down:(BOOL)down {
    if (_state != RDPStateConnected || !sc) return;
    RDPConn *c = self.conn;
    [c enqueue:^{ freerdp_input_send_keyboard_event_ex(c->ctx->input, down, FALSE, sc); }];
}
- (DWORD)codeFor:(NSEvent *)e { return PCScanCode(e.keyCode); }
- (void)syncLocks {
    if (_state != RDPStateConnected) return;
    UINT16 f = KBD_SYNC_NUM_LOCK | ((NSEvent.modifierFlags & NSEventModifierFlagCapsLock) ? KBD_SYNC_CAPS_LOCK : 0);
    RDPConn *c = self.conn;
    [c enqueue:^{ freerdp_input_send_focus_in_event(c->ctx->input, f); }];
}
- (BOOL)becomeFirstResponder { [self syncLocks]; return YES; }
- (BOOL)resignFirstResponder { [self releaseKeys]; return YES; }
- (void)releaseKeys {
    if (_mods & NSEventModifierFlagShift) [self scancode:RDP_SCANCODE_LSHIFT down:NO];
    if (_mods & NSEventModifierFlagControl) [self scancode:RDP_SCANCODE_LCONTROL down:NO];
    if (_mods & NSEventModifierFlagOption) [self scancode:RDP_SCANCODE_LMENU down:NO];
    _mods = 0; _cmdDown = NO;
}
- (void)flagsChanged:(NSEvent *)e {
    NSEventModifierFlags m = e.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask, d = m ^ _mods;
    _mods = m;
    if (d & NSEventModifierFlagShift) [self scancode:RDP_SCANCODE_LSHIFT down:(m & NSEventModifierFlagShift) != 0];
    if (d & NSEventModifierFlagControl) [self scancode:RDP_SCANCODE_LCONTROL down:(m & NSEventModifierFlagControl) != 0];
    if (d & NSEventModifierFlagOption) [self scancode:RDP_SCANCODE_LMENU down:(m & NSEventModifierFlagOption) != 0];
    if (d & NSEventModifierFlagCapsLock) [self syncLocks];
    if (d & NSEventModifierFlagCommand) {
        if (m & NSEventModifierFlagCommand) { _cmdDown = YES; _cmdUsed = NO; }
        else if (_cmdDown) {   // Command pressed on its own opens Start
            _cmdDown = NO;
            if (!_cmdUsed) { [self scancode:RDP_SCANCODE_LWIN down:YES]; [self scancode:RDP_SCANCODE_LWIN down:NO]; }
        }
    }
}
- (void)keyDown:(NSEvent *)e { [self scancode:[self codeFor:e] down:YES]; }
- (void)keyUp:(NSEvent *)e { [self scancode:[self codeFor:e] down:NO]; }
// Command+C/V/X/A/Z and similar act as Ctrl in Windows; other letters act as the Windows key.
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    if (self.window.firstResponder != self || _state != RDPStateConnected || e.type != NSEventTypeKeyDown) return NO;
    NSString *k = e.charactersIgnoringModifiers.lowercaseString;
    if ((e.modifierFlags & NSEventModifierFlagControl) && (e.modifierFlags & NSEventModifierFlagOption) && e.keyCode == 36) { [self.delegate rdpViewToggleFullScreen:self]; return YES; }
    if (!(e.modifierFlags & NSEventModifierFlagCommand)) return NO;
    _cmdUsed = YES;
    if (k.length != 1 || [@"qhmw,`" containsString:k]) return NO;   // stay with the Mac app
    DWORD mod = [@"cvxazysfnpbiu" containsString:k] ? RDP_SCANCODE_LCONTROL : RDP_SCANCODE_LWIN, sc = [self codeFor:e];
    if ([k isEqualToString:@"v"]) [self checkPasteboard];
    [self scancode:mod down:YES]; [self scancode:sc down:YES]; [self scancode:sc down:NO]; [self scancode:mod down:NO];
    return YES;
}
- (void)sendCtrlAltDel {
    DWORD k[] = { RDP_SCANCODE_LCONTROL, RDP_SCANCODE_LMENU, RDP_SCANCODE_DELETE };
    for (int i = 0; i < 3; i++) [self scancode:k[i] down:YES];
    for (int i = 2; i >= 0; i--) [self scancode:k[i] down:NO];
}
- (void)typeText:(NSString *)text {
    NSString *t = [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"] stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    [self typeFrom:0 of:t conn:self.conn];
}
- (void)typeFrom:(NSUInteger)i of:(NSString *)t conn:(RDPConn *)c {
    if (c != self.conn || _state != RDPStateConnected || i >= t.length) return;
    NSUInteger end = MIN(t.length, i + 20);
    for (; i < end; i++) {
        unichar u = [t characterAtIndex:i];
        DWORD sc = u == '\n' ? RDP_SCANCODE_RETURN : u == '\t' ? RDP_SCANCODE_TAB : 0;
        if (sc) { [self scancode:sc down:YES]; [self scancode:sc down:NO]; }
        else [c enqueue:^{
            freerdp_input_send_unicode_keyboard_event(c->ctx->input, 0, u);
            freerdp_input_send_unicode_keyboard_event(c->ctx->input, KBD_FLAGS_RELEASE, u);
        }];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self typeFrom:end of:t conn:c]; });
}
@end
