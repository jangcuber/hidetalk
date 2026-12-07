// 카톡 열기 우회 (SPEC LAB1): principal class of the Safari web extension. The content
// script does all the work and sends no native messages, so every request ends at once.
#import <Foundation/Foundation.h>
@interface KTCOpenLinkHandler : NSObject <NSExtensionRequestHandling>
@end
@implementation KTCOpenLinkHandler
- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    [context completeRequestReturningItems:@[] completionHandler:nil];
}
@end
