#import <Foundation/Foundation.h>

/// Runs `block`, turning an Objective-C exception (AVAudioEngine raises them) into an NSError.
BOOL ProbeTryObjC(void (NS_NOESCAPE ^block)(void), NSError **error) __attribute__((swift_error(none)));
