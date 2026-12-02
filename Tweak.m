// Tweak.m  — Cooking Fever (com.nordcurrent.canteenhd) sideload IAP unlock
// Two jobs:
//   1) neutralize the "please update" gate  -> -needUpdate / -forceUpdate -> NO
//   2) forge StoreKit 1 purchases            -> fake a Purchased SKPaymentTransaction
// StoreKit hooks are installed LAZILY and retried: a dylib injected at load time
// can run before StoreKit has registered its classes, which is why the one-shot
// version silently didn't intercept the buy and let real StoreKit fail with
// "cannot connect to the App Store". We now retry, force +canMakePayments, and
// deliver a self-contained SKPaymentTransaction subclass (no private-ivar poking).

#import <Foundation/Foundation.h>
#import <StoreKit/StoreKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

#define TAG @"[CF-IAP] "

// ---------------- fabricated purchased transaction ----------------
@interface CFPurchasedTransaction : SKPaymentTransaction
@property (nonatomic, strong) SKPayment *cfPayment;
@property (nonatomic, copy)   NSString  *cfIdentifier;
@end

@implementation CFPurchasedTransaction
- (instancetype)init                               { return self; } // self-contained; no superclass state
- (SKPayment *)payment                            { return self.cfPayment; }
- (SKPaymentTransactionState)transactionState     { return SKPaymentTransactionStatePurchased; }
- (NSString *)transactionIdentifier               { return self.cfIdentifier ?: @"CF-FREE-0001"; }
- (NSDate *)transactionDate                       { return [NSDate date]; }
- (NSData *)transactionReceipt                    { return [NSData data]; }
- (NSError *)error                                { return nil; }
- (SKPaymentTransaction *)originalTransaction     { return nil; }
@end

static BOOL cf_return_no (id s, SEL c) { return NO;  }
static BOOL cf_return_yes(id s, SEL c) { return YES; }

// ---------------- observers live in a private ivar on SKPaymentQueue ----------------
static Ivar find_ivar(Class cls, const char *name) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) return iv;
    }
    return NULL;
}
static NSArray *queue_observers(SKPaymentQueue *q) {
    id v = nil;
    Ivar iv = find_ivar([q class], "_observers");
    if (!iv) iv = find_ivar([q class], "observers");
    if (iv) v = object_getIvar(q, iv);
    if (!v) { @try { v = [q valueForKey:@"observers"]; } @catch (__unused NSException *e) {} }
    if (!v) return @[];
    if ([v isKindOfClass:[NSArray class]]) return v;
    if ([v respondsToSelector:@selector(allObjects)]) return [v allObjects];
    return @[];
}

// ---------------- intercept the buy ----------------
static void hook_addPayment(id self, SEL _cmd, SKPayment *payment) {
    NSLog(@"%@addPayment %@", TAG, payment.productIdentifier);
    CFPurchasedTransaction *tx = [[CFPurchasedTransaction alloc] init];
    tx.cfPayment    = payment;
    tx.cfIdentifier = [[NSUUID UUID] UUIDString];
    NSArray *obs = queue_observers((SKPaymentQueue *)self);
    NSLog(@"%@observers=%lu", TAG, (unsigned long)obs.count);
    for (id o in obs) {
        if ([o respondsToSelector:@selector(paymentQueue:updatedTransactions:)]) {
            [(id<SKPaymentTransactionObserver>)o paymentQueue:(SKPaymentQueue *)self
                                          updatedTransactions:@[tx]];
        }
    }
    // do NOT call original — real StoreKit would fail on a re-signed app / unknown vendor products
}
static void hook_finish(id self, SEL _cmd, SKPaymentTransaction *tx) { /* swallowed */ }

// backups on the base class for any real transaction that still arrives
static SKPaymentTransactionState hook_state(id self, SEL _cmd) { return SKPaymentTransactionStatePurchased; }
static NSError *hook_error(id self, SEL _cmd) { return nil; }

// ---------------- (re)install hooks; safe to call repeatedly ----------------
static int install_storekit_hooks(void) {
    Class q  = objc_getClass("SKPaymentQueue");
    Class tx = objc_getClass("SKPaymentTransaction");
    if (!q || !tx) return 0;
    // class method +canMakePayments -> YES
    Method cm = class_getClassMethod(q, @selector(canMakePayments));
    if (cm) method_setImplementation(cm, (IMP)cf_return_yes);
    // instance methods
    Method m = class_getInstanceMethod(q, @selector(addPayment:));
    if (m) method_setImplementation(m, (IMP)hook_addPayment);
    Method f = class_getInstanceMethod(q, @selector(finishTransaction:));
    if (f) method_setImplementation(f, (IMP)hook_finish);
    Method s = class_getInstanceMethod(tx, @selector(transactionState));
    if (s) method_setImplementation(s, (IMP)hook_state);
    Method e = class_getInstanceMethod(tx, @selector(error));
    if (e) method_setImplementation(e, (IMP)hook_error);
    return 1;
}

// ---------------- disable the update gate ----------------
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

// ---------------- entry ----------------
__attribute__((constructor))
static void cfi_init(void) {
    int sk  = install_storekit_hooks();
    int upd = install_update_hooks();
    NSLog(@"%@loaded  storekit=%d  updateHooks=%d", TAG, sk, upd);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        int a = install_storekit_hooks(); int b = install_update_hooks();
        NSLog(@"%@retry @1.5s  storekit=%d  updateHooks=%d", TAG, a, b);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        int a = install_storekit_hooks(); int b = install_update_hooks();
        NSLog(@"%@retry @5s   storekit=%d  updateHooks=%d", TAG, a, b);
    });
}
