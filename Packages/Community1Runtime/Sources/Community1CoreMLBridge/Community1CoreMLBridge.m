#import "Community1CoreMLBridge.h"

@implementation Community1CoreMLPrediction

+ (nullable id<MLFeatureProvider>)predictWithModel:(MLModel *)model
                                         features:(id<MLFeatureProvider>)features
                                            error:(NSError **)error {
    // Core ML can raise an Objective-C exception while binding output buffers.
    // Keep the exception within Objective-C so Swift receives a normal error.
    @try {
        return [model predictionFromFeatures:features error:error];
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"Community1CoreMLPrediction"
                                        code:1
                                    userInfo:@{
                NSLocalizedDescriptionKey: exception.reason ?: exception.name
            }];
        }
        return nil;
    }
}

@end
