#import <CoreML/CoreML.h>

NS_ASSUME_NONNULL_BEGIN

@interface Community1CoreMLPrediction : NSObject

+ (nullable id<MLFeatureProvider>)predictWithModel:(MLModel *)model
                                         features:(id<MLFeatureProvider>)features
                                            error:(NSError **)error
    NS_SWIFT_NAME(predict(model:features:));

@end

NS_ASSUME_NONNULL_END
