#import "VoiceSession.h"
#import <AVFoundation/AVFoundation.h>
#import <WebRTC/WebRTC.h>
#import <arpa/inet.h>
#import <errno.h>
#import <math.h>
#import <sys/socket.h>
#import <unistd.h>

#ifndef STABLE_GIT_COMMIT
#define STABLE_GIT_COMMIT "dev"
#endif

// Same-build private protocol from codex-realtime-webrtc. SDP stays in memory.
static const uint32_t FrameLimit = 128 * 1024;
static const NSUInteger SDPLimit = 64 * 1024;
static NSString *const DefaultMicrophone = @"iPhone microphone";
static NSString *const DefaultSpeaker = @"iPhone speaker";

static BOOL transfer(int fd, void *buffer, size_t count, BOOL writing) {
    uint8_t *cursor = buffer;
    while (count) {
        ssize_t n = writing ? write(fd, cursor, count) : read(fd, cursor, count);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        cursor += n;
        count -= (size_t)n;
    }
    return YES;
}

static NSDictionary *readFrame(int fd) {
    uint32_t length;
    if (!transfer(fd, &length, sizeof(length), NO)) return nil;
    length = ntohl(length);
    if (!length || length > FrameLimit) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:length];
    if (!transfer(fd, data.mutableBytes, length, NO)) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [object isKindOfClass:NSDictionary.class] ? object : nil;
}

static BOOL writeFrame(int fd, NSDictionary *message) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:message options:0 error:nil];
    if (!data.length || data.length > FrameLimit) return NO;
    uint32_t length = htonl((uint32_t)data.length);
    return transfer(fd, &length, sizeof(length), YES) &&
           transfer(fd, (void *)data.bytes, data.length, YES);
}

static BOOL fields(id value, NSArray<NSString *> *keys) {
    return [value isKindOfClass:NSDictionary.class] &&
        [[NSSet setWithArray:[value allKeys]] isEqualToSet:[NSSet setWithArray:keys]];
}

static BOOL isBool(id val) {
    return [val isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)val) == CFBooleanGetTypeID();
}

static BOOL validSDP(NSString *sdp) {
    return [sdp isKindOfClass:NSString.class] && sdp.length &&
           [sdp lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= SDPLimit;
}

static BOOL waitUntil(dispatch_semaphore_t signal, dispatch_time_t deadline) {
    return dispatch_semaphore_wait(signal, deadline) == 0;
}

static dispatch_time_t seconds(int value) {
    return dispatch_time(DISPATCH_TIME_NOW, (int64_t)value * NSEC_PER_SEC);
}

@interface CodexVoiceSession : NSObject <RTCPeerConnectionDelegate, RTCDataChannelDelegate, RTCAudioSessionDelegate>
@property(nonatomic, strong) RTCPeerConnectionFactory *factory;
@property(nonatomic, strong) RTCPeerConnection *peer;
@property(nonatomic, strong) RTCAudioTrack *microphone;
@property(nonatomic, strong) RTCDataChannel *events;
@property(nonatomic, strong) dispatch_semaphore_t gathered;
@property(nonatomic, strong) dispatch_semaphore_t channelChanged;
@property(atomic) BOOL speakerSuppressed;
@property(nonatomic) BOOL devicesOpened;
@property(nonatomic) BOOL announcedAudio;
@property(atomic) BOOL audioFailed;
@property(nonatomic) BOOL answered;
- (NSDictionary *)replyTo:(NSDictionary *)request code:(int *)code;
- (void)close;
@end

static BOOL hostEndedAudio;

@implementation CodexVoiceSession

- (instancetype)init {
    if ((self = [super init])) {
        _speakerSuppressed = YES;
        _gathered = dispatch_semaphore_create(0);
        _channelChanged = dispatch_semaphore_create(0);
    }
    return self;
}

// Manual audio must be in effect before a peer can negotiate a track. In
// particular, starting the SDP exchange must never start the iOS audio unit.
- (BOOL)initializeRuntime {
    static BOOL sslReady;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        RTCSetMinDebugLogLevel(RTCLoggingSeverityNone);
        sslReady = RTCInitializeSSL();
    });
    if (!sslReady) return NO;
    RTCAudioSession *audio = RTCAudioSession.sharedInstance;
    audio.useManualAudio = YES;
    audio.isAudioEnabled = NO;
    _factory = [[RTCPeerConnectionFactory alloc] init];
    return _factory != nil;
}

- (NSString *)offer {
    RTCConfiguration *config = [[RTCConfiguration alloc] init];
    config.sdpSemantics = RTCSdpSemanticsUnifiedPlan;
    RTCMediaConstraints *constraints = [[RTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];
    _peer = [_factory peerConnectionWithConfiguration:config constraints:constraints delegate:self];
    RTCAudioSource *source = [_factory audioSourceWithConstraints:constraints];
    _microphone = [_factory audioTrackWithSource:source trackId:@"codex-microphone"];
    _microphone.isEnabled = NO;
    if (![_peer addTrack:_microphone streamIds:@[@"codex-voice"]]) return nil;
    RTCDataChannelConfiguration *channelConfig = [[RTCDataChannelConfiguration alloc] init];
    channelConfig.isOrdered = YES;
    _events = [_peer dataChannelForLabel:@"oai-events" configuration:channelConfig];
    if (!_events) return nil;
    _events.delegate = self;

    dispatch_time_t deadline = seconds(15);
    dispatch_semaphore_t generated = dispatch_semaphore_create(0);
    __block RTCSessionDescription *offer;
    [_peer offerForConstraints:constraints completionHandler:^(RTCSessionDescription *sdp, NSError *error) {
        if (!error) offer = sdp;
        dispatch_semaphore_signal(generated);
    }];
    if (!waitUntil(generated, deadline) || !offer) return nil;
    if (![self setDescription:offer local:YES deadline:deadline]) return nil;
    while (_peer.iceGatheringState != RTCIceGatheringStateComplete) {
        if (!waitUntil(_gathered, deadline)) return nil;
    }
    return _peer.localDescription.sdp;
}

- (BOOL)setDescription:(RTCSessionDescription *)sdp local:(BOOL)local deadline:(dispatch_time_t)deadline {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL success = NO;
    void (^completion)(NSError *) = ^(NSError *error) {
        success = !error;
        dispatch_semaphore_signal(done);
    };
    if (local) [_peer setLocalDescription:sdp completionHandler:completion];
    else [_peer setRemoteDescription:sdp completionHandler:completion];
    return waitUntil(done, deadline) && success;
}

- (NSDictionary *)answer:(NSString *)sdp {
    dispatch_time_t deadline = seconds(15);
    RTCSessionDescription *description = [[RTCSessionDescription alloc] initWithType:RTCSdpTypeAnswer sdp:sdp];
    if (![self setDescription:description local:NO deadline:deadline]) return nil;
    while (_events.readyState != RTCDataChannelStateOpen) {
        if (_events.readyState == RTCDataChannelStateClosed || _peer.iceConnectionState == RTCIceConnectionStateFailed) return nil;
        if (!waitUntil(_channelChanged, deadline)) return @{@"type":@"transportTimedOut"};
    }
    _answered = YES;
    return @{@"type":@"transportReady"};
}

- (BOOL)openDevices:(NSDictionary *)selection {
    if (![selection isKindOfClass:NSDictionary.class]) return NO;
    // One logical mono route follows the user's system route, including a
    // headset. Do not silently substitute for a previously pinned device.
    NSSet *allowed = [NSSet setWithArray:@[@"microphone", @"speaker", @"channel"]];
    if (![[NSSet setWithArray:selection.allKeys] isSubsetOfSet:allowed]) return NO;
    for (NSString *key in @[@"microphone", @"speaker"]) {
        id name = selection[key];
        NSString *expected = [key isEqual:@"microphone"] ? DefaultMicrophone : DefaultSpeaker;
        if (name && name != NSNull.null && ![expected isEqual:name]) return NO;
    }
    id channel = selection[@"channel"];
    if (channel && channel != NSNull.null && (![channel isEqual:@[@1]] || isBool(channel[0]))) return NO;
    if (AVAudioSession.sharedInstance.recordPermission != AVAudioSessionRecordPermissionGranted) return NO;
    RTCAudioSession *audio = RTCAudioSession.sharedInstance;
    RTCAudioSessionConfiguration *config = [RTCAudioSessionConfiguration webRTCConfiguration];
    config.category = AVAudioSessionCategoryPlayAndRecord;
    config.mode = AVAudioSessionModeVoiceChat;
    config.categoryOptions = AVAudioSessionCategoryOptionAllowBluetooth | AVAudioSessionCategoryOptionDefaultToSpeaker;
    [RTCAudioSessionConfiguration setWebRTCConfiguration:config];
    // WebRTC owns activation for the lifetime of its VoiceProcessingIO unit.
    // Creating another AVAudioSession activation here would open the route
    // before the first unmute and race WebRTC's shutdown.
    [audio addDelegate:self];
    _devicesOpened = YES;
    return YES;
}

- (void)applyMicrophoneMuted:(BOOL)muted speakerSuppressed:(BOOL)suppressed {
    self.speakerSuppressed = suppressed;
    _microphone.isEnabled = !muted;
    for (RTCRtpReceiver *receiver in _peer.receivers) {
        if ([receiver.track.kind isEqualToString:kRTCMediaStreamTrackKindAudio]) receiver.track.isEnabled = !suppressed;
    }
    @synchronized (CodexVoiceSession.class) {
        BOOL enabled = !hostEndedAudio && (!muted || !suppressed);
        RTCAudioSession.sharedInstance.isAudioEnabled = enabled;
        if (enabled && !_announcedAudio) {
            _announcedAudio = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSNotificationCenter.defaultCenter postNotificationName:@"CodexVoiceDevicesDidOpen" object:nil];
            });
        }
    }
}

- (NSDictionary *)levels {
    // WebRTC stats expose levels in [0,1], without exposing audio samples.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block unsigned mic = 0, speaker = 0;
    [_peer statisticsWithCompletionHandler:^(RTCStatisticsReport *report) {
        for (RTCStatistics *stat in report.statistics.allValues) {
            if (![stat.values[@"kind"] isEqual:@"audio"]) continue;
            NSNumber *level = (NSNumber *)stat.values[@"audioLevel"];
            if (![level isKindOfClass:NSNumber.class] || !isfinite(level.doubleValue)) continue;
            unsigned peak = (unsigned)lround(fmin(1.0, fmax(0.0, level.doubleValue)) * INT16_MAX);
            if ([stat.type isEqualToString:@"media-source"]) mic = MAX(mic, peak);
            if ([stat.type isEqualToString:@"inbound-rtp"]) speaker = MAX(speaker, peak);
        }
        dispatch_semaphore_signal(done);
    }];
    if (!waitUntil(done, seconds(2))) return nil;
    return @{@"microphonePeak": @(_microphone.isEnabled ? mic : 0),
             @"speakerPeak": @(self.speakerSuppressed ? 0 : speaker)};
}

- (NSDictionary *)replyTo:(NSDictionary *)m code:(int *)code {
    NSString *kind = m[@"type"];
    *code = 32;  // ControlSequence; preserve upstream's non-sensitive exit phases.
    if (![kind isKindOfClass:NSString.class]) return nil;
    if ([kind isEqual:@"close"] && fields(m, @[@"type"])) {
        [self close];
        return @{@"type":@"closed"};
    }
    if ([kind isEqual:@"initializeRuntime"] && fields(m, @[@"type"]) && !_factory) {
        *code = 23;
        return [self initializeRuntime] ? @{@"type":@"runtimeReady"} : nil;
    }
    if ([kind isEqual:@"listDevices"] && fields(m, @[@"type", @"kind"]) &&
        ([@[@"input", @"output"] containsObject:m[@"kind"]])) {
        NSString *name = [m[@"kind"] isEqual:@"input"] ? DefaultMicrophone : DefaultSpeaker;
        return @{@"type":@"deviceList", @"devices":@[@{@"name":name, @"channels":@1, @"isDefault":@YES}]};
    }
    if (!_factory) return nil;
    if ([kind isEqual:@"startTransport"] && fields(m, @[@"type"]) && !_peer) {
        *code = 24;
        NSString *sdp = [self offer];
        return validSDP(sdp) ? @{@"type":@"offer", @"sdp":sdp} : nil;
    }
    if ([kind isEqual:@"applyAnswer"] && fields(m, @[@"type", @"sdp"]) && _peer && !_answered && validSDP(m[@"sdp"])) {
        *code = 24;
        return [self answer:m[@"sdp"]];
    }
    if ([kind isEqual:@"openDevices"] && fields(m, @[@"type", @"selection"]) && _answered && !_devicesOpened) {
        *code = 25;
        return [self openDevices:m[@"selection"]] ? @{@"type":@"devicesOpened"} : nil;
    }
    // The CLI polls its meters as soon as it has an offer, even while the
    // remote answer is pending. No device is open during that interval.
    if ([kind isEqual:@"inspectAudio"] && fields(m, @[@"type"]) && _peer && !_devicesOpened) {
        return @{@"type":@"audioState", @"state":@{@"microphonePeak":@0, @"speakerPeak":@0}};
    }
    if (!_devicesOpened) return nil;
    if (self.audioFailed) { *code = 37; return nil; }
    if ([kind isEqual:@"setAudioControls"] && fields(m, @[@"type", @"controls"])) {
        NSDictionary *controls = m[@"controls"];
        if (!fields(controls, @[@"microphoneMuted", @"speakerSuppressed"]) ||
            !isBool(controls[@"microphoneMuted"]) || !isBool(controls[@"speakerSuppressed"])) return nil;
        [self applyMicrophoneMuted:[controls[@"microphoneMuted"] boolValue]
                speakerSuppressed:[controls[@"speakerSuppressed"] boolValue]];
        return @{@"type":@"audioControlsApplied"};
    }
    if ([kind isEqual:@"inspectAudio"] && fields(m, @[@"type"])) {
        *code = 28;
        if (_events.readyState != RTCDataChannelStateOpen || _peer.iceConnectionState == RTCIceConnectionStateFailed) return nil;
        NSDictionary *state = [self levels];
        return state ? @{@"type":@"audioState", @"state":state} : nil;
    }
    return nil;
}

- (void)close {
    if (_factory) RTCAudioSession.sharedInstance.isAudioEnabled = NO;
    _microphone.isEnabled = NO;
    _events.delegate = nil;
    [_events close];
    _peer.delegate = nil;
    [_peer close];
    _events = nil;
    _peer = nil;
    _microphone = nil;
    _factory = nil;
    if (_devicesOpened) {
        [RTCAudioSession.sharedInstance removeDelegate:self];
        _devicesOpened = NO;
    }
}

- (void)audioSession:(RTCAudioSession *)session audioUnitStartFailedWithError:(NSError *)error { self.audioFailed = YES; }
- (void)audioSessionMediaServerTerminated:(RTCAudioSession *)session { self.audioFailed = YES; }

- (void)peerConnection:(RTCPeerConnection *)pc didChangeIceGatheringState:(RTCIceGatheringState)state {
    if (state == RTCIceGatheringStateComplete) dispatch_semaphore_signal(_gathered);
}
- (void)dataChannelDidChangeState:(RTCDataChannel *)channel { dispatch_semaphore_signal(_channelChanged); }
- (void)peerConnection:(RTCPeerConnection *)pc didChangeIceConnectionState:(RTCIceConnectionState)state {
    if (state == RTCIceConnectionStateFailed) dispatch_semaphore_signal(_channelChanged);
}
- (void)peerConnection:(RTCPeerConnection *)pc didAddReceiver:(RTCRtpReceiver *)receiver streams:(NSArray<RTCMediaStream *> *)streams {
    if ([receiver.track.kind isEqualToString:kRTCMediaStreamTrackKindAudio]) receiver.track.isEnabled = !self.speakerSuppressed;
}
// Application events and transcripts use Codex's app-server sideband.
- (void)dataChannel:(RTCDataChannel *)channel didReceiveMessageWithBuffer:(RTCDataBuffer *)buffer {}
- (void)peerConnection:(RTCPeerConnection *)pc didChangeSignalingState:(RTCSignalingState)state {}
- (void)peerConnection:(RTCPeerConnection *)pc didAddStream:(RTCMediaStream *)stream {}
- (void)peerConnection:(RTCPeerConnection *)pc didRemoveStream:(RTCMediaStream *)stream {}
- (void)peerConnectionShouldNegotiate:(RTCPeerConnection *)pc {}
- (void)peerConnection:(RTCPeerConnection *)pc didGenerateIceCandidate:(RTCIceCandidate *)candidate {}
- (void)peerConnection:(RTCPeerConnection *)pc didRemoveIceCandidates:(NSArray<RTCIceCandidate *> *)candidates {}
- (void)peerConnection:(RTCPeerConnection *)pc didOpenDataChannel:(RTCDataChannel *)channel {}
@end

void CodexVoicePrepareAudio(void) {
    @synchronized (CodexVoiceSession.class) { hostEndedAudio = NO; }
}

void CodexVoiceDisableAudio(void) {
    @synchronized (CodexVoiceSession.class) {
        hostEndedAudio = YES;
        RTCAudioSession.sharedInstance.isAudioEnabled = NO;
    }
}

int CodexVoiceRun(int inputFD, int outputFD) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
    if (![lock tryLock]) return 32;
    int code = 20;
    @autoreleasepool {
        int yes = 1;
        setsockopt(outputFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        NSDictionary *hello = readFrame(inputFD);
        NSDictionary *expected = @{@"type":@"hello", @"protocol":@1, @"buildCommit":@STABLE_GIT_COMMIT};
        if ([expected isEqual:hello] && !isBool(hello[@"protocol"]) && writeFrame(outputFD, @{@"type":@"ready"})) {
            CodexVoiceSession *session = [[CodexVoiceSession alloc] init];
            while (YES) {
                @autoreleasepool {
                    NSDictionary *request = readFrame(inputFD);
                    if (!request) { code = 20; break; }
                    NSDictionary *reply = [session replyTo:request code:&code];
                    if (!reply) break;
                    if (!writeFrame(outputFD, reply)) { code = 30; break; }
                    if ([reply[@"type"] isEqual:@"closed"] || [reply[@"type"] isEqual:@"transportTimedOut"]) {
                        code = 0;
                        break;
                    }
                }
            }
            [session close];
        }
    }
    [lock unlock];
    return code;
}
