#import "ObjCExceptionCatcher.h"

NSString * _Nullable TFCatchObjCException(void (NS_NOESCAPE ^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        NSString *name = exception.name ?: @"NSException";
        NSString *reason = exception.reason ?: @"Unknown reason";
        return [NSString stringWithFormat:@"%@: %@", name, reason];
    }
}
