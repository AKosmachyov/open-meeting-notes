#import "Community1CoreMLBridge.h"

@interface ThrowingCoreMLModel : NSObject
@end

@implementation ThrowingCoreMLModel
- (id<MLFeatureProvider>)predictionFromFeatures:(id<MLFeatureProvider>)features
                                         error:(NSError **)error {
    [NSException raise:NSInternalInconsistencyException format:@"Test output binding failure"];
    return nil;
}
@end

int main(void) {
    @autoreleasepool {
        MLModel *model = (MLModel *)[ThrowingCoreMLModel new];
        NSError *error = nil;
        MLDictionaryFeatureProvider *features =
            [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{} error:&error];
        if (features == nil) {
            NSLog(@"Could not create test inputs: %@", error);
            return 1;
        }
        id<MLFeatureProvider> result =
            [Community1CoreMLPrediction predictWithModel:model features:features error:&error];
        if (result != nil || ![error.domain isEqualToString:@"Community1CoreMLPrediction"] ||
            ![error.localizedDescription isEqualToString:@"Test output binding failure"]) {
            NSLog(@"Expected the prediction exception as an NSError, received: %@", error);
            return 1;
        }
        puts("Community-1 Core ML prediction exception check passed.");
        return 0;
    }
}
