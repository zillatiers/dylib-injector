// Tweak.m
// StoreKit-1 purchase forger for Cooking Fever (com.nordcurrent.canteenhd 27.1.3)
// Inject into the already-decrypted, re-signed IPA with Sideloadly.
// Pure Objective-C runtime swizzling — no Theos, no Substrate, no libhooker.
//
// Flow: the game builds an SKPayment and calls -[SKPaymentQueue addPayment:].
// We intercept that, fabricate a Purchased SKPaymentTransaction for the same
// product, and hand it straight to the game's own SKPaymentTransactionObserver.
// The game's normal completion path (IAPManager -> onIapTransaction:... -> C++
// Canteen::Currency grant) then fires and writes the gems/coins into the local
// savegame. StoreKit never sees the payment, so it never fails or double-fires.

#import <Foundation/Foundation.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import <stdio.h>

#define TAG @"[CF-IAP] "

// ---- runtime helpers (private ivars are set by name, undecorated or _decorated) ----
static Ivar find_ivar(Class cls, const char *name) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) return iv;
    }
    return NULL;
}
static Ivar find_ivar2(Class cls, const char *name) {
    Ivar iv = find_ivar(cls, name);
    if (iv) return iv;
    char alt[160];
    snprintf(alt, sizeof(alt), "_%s", name);
    return find_ivar(cls, alt);
}
static void set_obj(id obj, const char *name, id val) {
    Ivar iv = find_ivar2(object_getClass(obj), name);
    if (!iv) iv = find_ivar2([obj class], name);
    if (!iv) return;
    const char *t = ivar_getTypeEncoding(iv);
    if (t && (t[0] == '@' || t[0] == '#')) object_setIvar(obj, iv, val);
}
static void set_scalar(id obj, const char *name, void *val, size_t sz) {
    Ivar iv = find_ivar2(object_getClass(obj), name);
    if (!iv) iv = find_ivar2([obj class], name);
    if (!iv) return;
    ptrdiff_t off = ivar_getOffset(iv);
    memcpy((uint8_t *)(__bridge void *)obj + off, val, sz);
}

// ---- observers live in a private ivar on SKPaymentQueue ----
static NSArray *queue_observers(SKPaymentQueue *q) {
    id v = nil;
    Ivar iv = find_ivar2([q class], "observers");
    if (iv) v = object_getIvar(q, iv);
    if (!v) { @try { v = [q valueForKey:@"observers"]; } @catch (__unused NSException *e) {} }
    if (!v) return @[];
    if ([v isKindOfClass:[NSArray class]]) return v;
    if ([v respondsToSelector:@selector(allObjects)]) return [v allObjects];
    return @[];
}

// ---- fabricate a Purchased transaction for the payment the player tapped ----
static SKPaymentTransaction *make_purchased(SKPayment *payment) {
    Class cls = objc_getClass("SKPaymentTransaction");
    id tx = [[cls alloc] init];
    set_obj(tx, "payment", payment);
    NSInteger state = SKPaymentTransactionStatePurchased; // 1
    set_scalar(tx, "transactionState", &state, sizeof(state));
    set_obj(tx, "transactionIdentifier", [[NSUUID UUID] UUIDString]);
    set_obj(tx, "transactionDate", [NSDate date]);
    // non-nil plausible blob so apps that null-check the receipt are satisfied
    static const uint8_t blob[] = {
        0x30,0x1f,0x02,0x01,0x00,0x02,0x06,0x01,0x02,0x03,0x04,0x05,0x06,
        0x30,0x12,0x04,0x10,'c','o','o','k','i','n','g','f','e','v','e','r','0','0','0','1'
    };
    set_obj(tx, "transactionReceipt", [NSData dataWithBytes:blob length:sizeof(blob)]);
    return tx;
}

// ---- swizzles ----
static void (*orig_addPayment)(id, SEL, SKPayment *);
static void hook_addPayment(id self, SEL _cmd, SKPayment *payment) {
    NSLog(@"%@addPayment %@", TAG, payment.productIdentifier);
    SKPaymentTransaction *tx = make_purchased(payment);
    if (!tx) { NSLog(@"%@could not allocate SKPaymentTransaction", TAG); return; }
    NSArray *obs = queue_observers((SKPaymentQueue *)self);
    NSLog(@"%@observers=%lu", TAG, (unsigned long)obs.count);
    for (id o in obs) {
        if ([o respondsToSelector:@selector(paymentQueue:updatedTransactions:)]) {
            [(id<SKPaymentTransactionObserver>)o paymentQueue:(SKPaymentQueue *)self
                                          updatedTransactions:@[tx]];
        }
    }
    // do not call original — StoreKit would fail the paid flow or double-deliver
}

static void (*orig_finish)(id, SEL, SKPaymentTransaction *);
static void hook_finish(id self, SEL _cmd, SKPaymentTransaction *tx) {
    NSLog(@"%@finishTransaction %@ (swallowed)", TAG, tx.payment.productIdentifier);
}

static SKPaymentTransactionState hook_state(id self, SEL _cmd) {
    return SKPaymentTransactionStatePurchased;
}
static NSError *hook_error(id self, SEL _cmd) {
    return nil; // socks down the "cannot connect to iTunes Store" error path
}

// ---- kill the "please update" gate ----
// The version/update model exposes -needUpdate and -forceUpdate BOOL getters;
// the update manager also has -checkAppVersion / -compareVersion:toVersion:.
// Force the decision to "no update needed" on any class that looks like that.
static BOOL cf_return_no(id self, SEL _cmd) { return NO; }

static int install_update_hooks(void) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return 0;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return 0;
    count = objc_getClassList(classes, count);
    int hits = 0;
    for (int i = 0; i < count; i++) {
        Class c = classes[i];
        if (!c) continue;
        BOOL hasNeed  = class_getInstanceMethod(c, @selector(needUpdate))  != NULL;
        BOOL hasForce = class_getInstanceMethod(c, @selector(forceUpdate)) != NULL;
        BOOL hasCheck = class_getInstanceMethod(c, @selector(checkAppVersion)) != NULL;
        if (!hasCheck && !(hasNeed && hasForce)) continue;
        if (hasNeed)  method_setImplementation(class_getInstanceMethod(c, @selector(needUpdate)),  (IMP)cf_return_no);
        if (hasForce) method_setImplementation(class_getInstanceMethod(c, @selector(forceUpdate)), (IMP)cf_return_no);
        hits++;
    }
    free(classes);
    return hits;
}

__attribute__((constructor))
static void cfi_init(void) {
    Class q  = objc_getClass("SKPaymentQueue");
    Class tx = objc_getClass("SKPaymentTransaction");
    if (q) {
        Method m = class_getInstanceMethod(q, @selector(addPayment:));
        if (m) { orig_addPayment = (void *)method_getImplementation(m);
                 method_setImplementation(m, (IMP)hook_addPayment); }
        Method f = class_getInstanceMethod(q, @selector(finishTransaction:));
        if (f) { orig_finish = (void *)method_getImplementation(f);
                 method_setImplementation(f, (IMP)hook_finish); }
    }
    if (tx) {
        Method s = class_getInstanceMethod(tx, @selector(transactionState));
        if (s) method_setImplementation(s, (IMP)hook_state);
        Method e = class_getInstanceMethod(tx, @selector(error));
        if (e) method_setImplementation(e, (IMP)hook_error);
    }
    int hits = install_update_hooks();
    NSLog(@"%@loaded  SKPaymentQueue=%p  SKPaymentTransaction=%p  updateHooks=%d", TAG, q, tx, hits);
    // class registration can lag on some Swift-injected paths — retry twice
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ install_update_hooks(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ install_update_hooks(); });
}
