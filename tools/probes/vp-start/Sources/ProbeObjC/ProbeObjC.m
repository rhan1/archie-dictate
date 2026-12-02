#import "ProbeObjC.h"

BOOL ProbeTryObjC(void (NS_NOESCAPE ^block)(void), NSError **error) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (error) *error = [NSError errorWithDomain:@"vp-start.objc" code:1 userInfo:@{
            NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @""]}];
        return NO;
    }
}
