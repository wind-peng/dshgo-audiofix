// DshGoAudioFix
// Runtime fix for the dshgo (dsh-Go) iOS voice-call crash:
//   -[AVAudioEngine connect:to:format:] -> AVAudioPlayerNodeImpl::SetOutputFormat
//   -> AVAE_RaiseException -> uncaught NSException -> abort (SIGABRT)
//
// The app connects its speech AVAudioPlayerNode to the main mixer with the
// network PCM format (16 kHz / mono / Int16 / interleaved). Once the call path
// enables voice processing the engine graph expects a hardware (48 kHz,
// Float32, deinterleaved) format, so the connection raises and the process
// aborts.
//
// This dylib does two things, purely with the Objective-C runtime so it needs
// no jailbreak substrate:
//   1. Swizzles AVAudioEngine's connect methods: when the source is an
//      AVAudioPlayerNode, the connection format is replaced by the mixer's
//      output format (Float32, deinterleaved) at the hardware sample rate.
//   2. Swizzles AVAudioPlayerNode's scheduleBuffer methods and converts the
//      incoming Int16 PCM buffer into the player's output format, so the node
//      never receives a mismatched buffer.
// Every hooked call is additionally wrapped in @try/@catch so that even an
// unexpected AVAE assertion cannot take the whole app down.

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <math.h>

static NSString *const kTag = @"[DshGoAudioFix]";

#pragma mark - Format helpers

static BOOL DSHFormatEqual(AVAudioFormat *a, AVAudioFormat *b) {
  if (a == b) return YES;
  if (!a || !b) return NO;
  return a.sampleRate == b.sampleRate &&
         a.channelCount == b.channelCount &&
         a.commonFormat == b.commonFormat &&
         a.isInterleaved == b.isInterleaved;
}

static AVAudioFormat *DSHMakeFloatFormat(double rate, AVAudioChannelCount channels) {
  if (rate <= 0.0) rate = 48000.0;
  if (channels == 0) channels = 1;
  return [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                          sampleRate:rate
                                            channels:channels
                                         interleaved:NO];
}

// The format the player node must be connected with: the destination's own
// output format, downgraded to a plain Float32 deinterleaved layout that the
// engine graph can always accept.
static AVAudioFormat *DSHPlayerTargetFormat(AVAudioFormat *requested, AVAudioNode *destination) {
  double rate = 0.0;
  AVAudioChannelCount channels = 0;
  if (destination) {
    @try {
      AVAudioFormat *f = [destination outputFormatForBus:0];
      if (f) {
        rate = f.sampleRate;
        channels = f.channelCount;
      }
    } @catch (NSException *e) {
      (void)e;
      rate = 0.0;
      channels = 0;
    }
  }
  if (rate <= 0.0) {
    rate = (requested && requested.sampleRate > 0.0) ? requested.sampleRate : 48000.0;
  }
  if (channels == 0) {
    channels = (requested && requested.channelCount > 0) ? requested.channelCount : 1;
  }
  return DSHMakeFloatFormat(rate, channels);
}

// Convert an arbitrary PCM buffer into the player's output format.
static AVAudioPCMBuffer *DSHConvertedBuffer(AVAudioPCMBuffer *buffer, AVAudioFormat *target) {
  if (!buffer || !target) return buffer;
  AVAudioFormat *source = buffer.format;
  if (!source || DSHFormatEqual(source, target)) return buffer;

  AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:source toFormat:target];
  if (!converter) {
    NSLog(@"%@ no converter %@ -> %@", kTag, source, target);
    return buffer;
  }

  double ratio = (source.sampleRate > 0.0) ? target.sampleRate / source.sampleRate : 1.0;
  AVAudioFrameCount capacity =
      (AVAudioFrameCount)llround((double)buffer.frameLength * ratio) + 256;
  if (capacity == 0) capacity = 1024;

  AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:target
                                                       frameCapacity:capacity];
  if (!out) return buffer;

  __block BOOL fed = NO;
  NSError *error = nil;
  AVAudioConverterOutputStatus status =
      [converter convertToBuffer:out
                           error:&error
              withInputFromBlock:^AVAudioBuffer *_Nullable(AVAudioPacketCount packets,
                                                          AVAudioConverterInputStatus *outStatus) {
    (void)packets;
    if (fed) {
      *outStatus = AVAudioConverterInputStatus_EndOfStream;
      return nil;
    }
    fed = YES;
    *outStatus = AVAudioConverterInputStatus_HaveData;
    return buffer;
  }];

  if (status == AVAudioConverterOutputStatus_Error || out.frameLength == 0) {
    NSLog(@"%@ convert failed (%ld): %@", kTag, (long)status, error);
    return buffer;
  }
  return out;
}

#pragma mark - AVAudioEngine connect hooks

static void (*gConnect3)(id, SEL, AVAudioNode *, AVAudioNode *, AVAudioFormat *);
static void (*gConnect5)(id, SEL, AVAudioNode *, AVAudioNode *, AVAudioNodeBus,
                         AVAudioNodeBus, AVAudioFormat *);

static void DSHConnect3(id self, SEL _cmd, AVAudioNode *source, AVAudioNode *destination,
                        AVAudioFormat *format) {
  if (source && [source isKindOfClass:[AVAudioPlayerNode class]]) {
    AVAudioFormat *target = DSHPlayerTargetFormat(format, destination);
    if (target && !DSHFormatEqual(format, target)) {
      @try {
        [(AVAudioEngine *)self disconnectNodeOutput:source];
      } @catch (NSException *e) {
        (void)e;
      }
      @try {
        gConnect3(self, _cmd, source, destination, target);
        NSLog(@"%@ player connected %.0f Hz / %u ch float32", kTag, target.sampleRate,
              (unsigned)target.channelCount);
        return;
      } @catch (NSException *e) {
        NSLog(@"%@ connect raised: %@", kTag, e.reason);
      }
      @try {
        gConnect3(self, _cmd, source, destination, DSHMakeFloatFormat(48000.0, 1));
        NSLog(@"%@ player connected with 48 kHz mono fallback", kTag);
        return;
      } @catch (NSException *e) {
        NSLog(@"%@ fallback connect raised: %@", kTag, e.reason);
        return; // never rethrow: an aborted app is worse than silent playback
      }
    }
  }
  @try {
    gConnect3(self, _cmd, source, destination, format);
  } @catch (NSException *e) {
    NSLog(@"%@ connect passthrough raised: %@", kTag, e.reason);
  }
}

static void DSHConnect5(id self, SEL _cmd, AVAudioNode *source, AVAudioNode *destination,
                        AVAudioNodeBus sourceBus, AVAudioNodeBus destinationBus,
                        AVAudioFormat *format) {
  if (source && [source isKindOfClass:[AVAudioPlayerNode class]]) {
    AVAudioFormat *target = DSHPlayerTargetFormat(format, destination);
    if (target && !DSHFormatEqual(format, target)) {
      @try {
        [(AVAudioEngine *)self disconnectNodeOutput:source];
      } @catch (NSException *e) {
        (void)e;
      }
      @try {
        gConnect5(self, _cmd, source, destination, sourceBus, destinationBus, target);
        return;
      } @catch (NSException *e) {
        NSLog(@"%@ connect(bus) raised: %@", kTag, e.reason);
      }
      @try {
        gConnect5(self, _cmd, source, destination, sourceBus, destinationBus,
                  DSHMakeFloatFormat(48000.0, 1));
        return;
      } @catch (NSException *e) {
        NSLog(@"%@ connect(bus) fallback raised: %@", kTag, e.reason);
        return;
      }
    }
  }
  @try {
    gConnect5(self, _cmd, source, destination, sourceBus, destinationBus, format);
  } @catch (NSException *e) {
    NSLog(@"%@ connect(bus) passthrough raised: %@", kTag, e.reason);
  }
}

#pragma mark - AVAudioPlayerNode scheduleBuffer hooks

static AVAudioFormat *DSHPlayerOutputFormat(id player) {
  AVAudioFormat *f = nil;
  @try {
    f = [player outputFormatForBus:0];
  } @catch (NSException *e) {
    (void)e;
    f = nil;
  }
  return (f && f.sampleRate > 0.0 && f.channelCount > 0) ? f : nil;
}

static void (*gSched2)(id, SEL, AVAudioPCMBuffer *, AVAudioNodeCompletionHandler);
static void (*gSched3)(id, SEL, AVAudioPCMBuffer *, AVAudioPlayerNodeCompletionCallbackType,
                       AVAudioPlayerNodeCompletionHandler);
static void (*gSched4)(id, SEL, AVAudioPCMBuffer *, AVAudioTime *,
                       AVAudioPlayerNodeBufferOptions, AVAudioNodeCompletionHandler);
static void (*gSched5)(id, SEL, AVAudioPCMBuffer *, AVAudioTime *,
                       AVAudioPlayerNodeBufferOptions,
                       AVAudioPlayerNodeCompletionCallbackType,
                       AVAudioPlayerNodeCompletionHandler);

static void DSHSchedule2(id self, SEL _cmd, AVAudioPCMBuffer *buffer,
                         AVAudioNodeCompletionHandler handler) {
  AVAudioFormat *target = DSHPlayerOutputFormat(self);
  AVAudioPCMBuffer *converted = target ? DSHConvertedBuffer(buffer, target) : buffer;
  @try {
    gSched2(self, _cmd, converted, handler);
  } @catch (NSException *e) {
    NSLog(@"%@ scheduleBuffer raised: %@", kTag, e.reason);
  }
}

static void DSHSchedule3(id self, SEL _cmd, AVAudioPCMBuffer *buffer,
                         AVAudioPlayerNodeCompletionCallbackType callbackType,
                         AVAudioPlayerNodeCompletionHandler handler) {
  AVAudioFormat *target = DSHPlayerOutputFormat(self);
  AVAudioPCMBuffer *converted = target ? DSHConvertedBuffer(buffer, target) : buffer;
  @try {
    gSched3(self, _cmd, converted, callbackType, handler);
  } @catch (NSException *e) {
    NSLog(@"%@ scheduleBuffer(callbackType) raised: %@", kTag, e.reason);
  }
}

static void DSHSchedule4(id self, SEL _cmd, AVAudioPCMBuffer *buffer, AVAudioTime *when,
                         AVAudioPlayerNodeBufferOptions options,
                         AVAudioNodeCompletionHandler handler) {
  AVAudioFormat *target = DSHPlayerOutputFormat(self);
  AVAudioPCMBuffer *converted = target ? DSHConvertedBuffer(buffer, target) : buffer;
  @try {
    gSched4(self, _cmd, converted, when, options, handler);
  } @catch (NSException *e) {
    NSLog(@"%@ scheduleBuffer(atTime) raised: %@", kTag, e.reason);
  }
}

static void DSHSchedule5(id self, SEL _cmd, AVAudioPCMBuffer *buffer, AVAudioTime *when,
                         AVAudioPlayerNodeBufferOptions options,
                         AVAudioPlayerNodeCompletionCallbackType callbackType,
                         AVAudioPlayerNodeCompletionHandler handler) {
  AVAudioFormat *target = DSHPlayerOutputFormat(self);
  AVAudioPCMBuffer *converted = target ? DSHConvertedBuffer(buffer, target) : buffer;
  @try {
    gSched5(self, _cmd, converted, when, options, callbackType, handler);
  } @catch (NSException *e) {
    NSLog(@"%@ scheduleBuffer(atTime:callbackType) raised: %@", kTag, e.reason);
  }
}

#pragma mark - install

static IMP DSHInstall(Class cls, SEL sel, IMP replacement) {
  if (!cls || !sel) return NULL;
  Method method = class_getInstanceMethod(cls, sel);
  if (!method) {
    NSLog(@"%@ method not found: %@ %@", kTag, cls, NSStringFromSelector(sel));
    return NULL;
  }
  return method_setImplementation(method, replacement);
}

__attribute__((constructor)) static void DSHInit(void) {
  Class engine = NSClassFromString(@"AVAudioEngine");
  Class player = NSClassFromString(@"AVAudioPlayerNode");
  if (engine) {
    gConnect3 = (void *)DSHInstall(engine, @selector(connect:to:format:), (IMP)DSHConnect3);
    gConnect5 = (void *)DSHInstall(engine, @selector(connect:to:fromBus:toBus:format:),
                                   (IMP)DSHConnect5);
  }
  if (player) {
    gSched2 = (void *)DSHInstall(player, @selector(scheduleBuffer:completionHandler:),
                                 (IMP)DSHSchedule2);
    gSched3 = (void *)DSHInstall(
        player, @selector(scheduleBuffer:completionCallbackType:completionHandler:),
        (IMP)DSHSchedule3);
    gSched4 = (void *)DSHInstall(
        player, @selector(scheduleBuffer:atTime:options:completionHandler:), (IMP)DSHSchedule4);
    gSched5 = (void *)DSHInstall(
        player,
        @selector(scheduleBuffer:atTime:options:completionCallbackType:completionHandler:),
        (IMP)DSHSchedule5);
  }
  NSLog(@"%@ loaded (connect=%d/%d schedule=%d/%d/%d/%d)", kTag, gConnect3 != NULL,
        gConnect5 != NULL, gSched2 != NULL, gSched3 != NULL, gSched4 != NULL, gSched5 != NULL);
}
