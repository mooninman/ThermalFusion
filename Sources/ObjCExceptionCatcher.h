#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Executes an Objective-C/AVFoundation block and catches any NSException.
/// Returns nil on success, or a formatted exception description string if an NSException was thrown.
NSString * _Nullable TFCatchObjCException(void (NS_NOESCAPE ^block)(void));

NS_ASSUME_NONNULL_END
