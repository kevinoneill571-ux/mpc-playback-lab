#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <AudioToolbox/AUCocoaUIView.h>
#import <AudioToolbox/AudioToolbox.h>
#include <AudioUnitSDK/MusicDeviceBase.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <memory>
#include <mutex>
#include <vector>

extern "C" {
struct RustVoice;
RustVoice* mpc_a01_new();
void mpc_a01_delete(RustVoice*);
void mpc_a01_trigger(RustVoice*, size_t, uint8_t);
void mpc_a01_next(RustVoice*, const void*, size_t, int32_t*);
}

@interface MPC1000A01ViewFactory : NSObject <AUCocoaUIBase>
@end

namespace {
using Frame = std::array<int16_t, 2>;
using Stereo = std::array<float, 2>;
constexpr size_t maxFrames = 2'646'000; // one minute at 44.1 kHz
constexpr AudioUnitPropertyID loadFile = 0x4D504301;
constexpr AudioUnitPropertyID sampleName = 0x4D504302;
constexpr AudioUnitPropertyID audition = 0x4D504303;
constexpr AudioUnitPropertyID chops = 0x4D504304;
constexpr AudioUnitPropertyID waveform = 0x4D504305;
constexpr AudioUnitPropertyID auditionPad = 0x4D504306;
constexpr UInt32 padCount = 16;
constexpr UInt32 firstNote = 36;
constexpr UInt32 waveBins = 512;

struct Chops {
    UInt32 frames = 0;
    UInt32 count = 1;
    std::array<UInt32, padCount + 1> positions {};
    std::array<UInt32, padCount> assignments {};

    explicit Chops(UInt32 frameCount = 0) : frames(frameCount) { positions[1] = frames; }

    bool isValid() const {
        if (!count || count > padCount || positions[0] || positions[count] != frames) return false;
        if (!frames && count != 1) return false;
        for (UInt32 i = 0; frames && i < count; ++i) {
            if (positions[i] >= positions[i + 1]) return false;
        }
        return std::all_of(assignments.begin(), assignments.end(), [&](auto slice) { return slice <= count; });
    }
};
using Waveform = std::array<float, waveBins>;
// Legacy file drags carry an array of absolute paths in one pasteboard item.
NSString* const legacyFileList = @"NSFilenamesPboardType";

NSArray<NSURL*>* droppedFiles(NSPasteboard* pasteboard) {
    NSArray<NSURL*>* urls = [pasteboard readObjectsForClasses:@[NSURL.class]
        options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count) return urls;

    id legacy = [pasteboard propertyListForType:legacyFileList];
    if ([legacy isKindOfClass:NSArray.class]) {
        NSMutableArray<NSURL*>* files = [NSMutableArray array];
        for (id entry in legacy) {
            if (![entry isKindOfClass:NSString.class] || ![entry hasPrefix:@"/"]) return @[];
            [files addObject:[NSURL fileURLWithPath:entry]];
        }
        return files;
    }
    return @[];
}

Waveform peaks(const std::vector<Frame>& pcm) {
    Waveform wave {};
    if (pcm.empty()) return wave;
    for (size_t bin = 0; bin < wave.size(); ++bin) {
        const auto start = bin * pcm.size() / wave.size();
        const auto end = std::max(start + 1, (bin + 1) * pcm.size() / wave.size());
        for (size_t i = start; i < end; ++i) {
            for (auto channel : pcm[i]) wave[bin] = std::max(wave[bin], std::abs(float(channel)) / 32768.f);
        }
    }
    return wave;
}
enum Parameter : AudioUnitParameterID { trimStart, trimEnd, level, pan };
struct ParameterSpec { const char* name; AudioUnitParameterUnit unit; float min, max, initial; };
constexpr ParameterSpec parameters[] = {
    {"Trim start", kAudioUnitParameterUnit_Percent, 0, 100, 0},
    {"Trim end", kAudioUnitParameterUnit_Percent, 0, 100, 100},
    {"Output gain", kAudioUnitParameterUnit_Decibels, -36, 6, 0},
    {"Pan", kAudioUnitParameterUnit_Pan, -1, 1, 0},
};

NSBundle* bundle() { return [NSBundle bundleForClass:[MPC1000A01ViewFactory class]]; }

struct AudioFileCloser {
    void operator()(OpaqueExtAudioFile* file) const { ExtAudioFileDispose(file); }
};

OSStatus readSample(NSURL* url, std::vector<Frame>& decoded) {
    ExtAudioFileRef ref = nullptr;
    auto status = ExtAudioFileOpenURL((__bridge CFURLRef)url, &ref);
    if (status != noErr) return status;
    std::unique_ptr<OpaqueExtAudioFile, AudioFileCloser> file(ref);
    AudioStreamBasicDescription source {};
    UInt32 size = sizeof(source);
    status = ExtAudioFileGetProperty(ref, kExtAudioFileProperty_FileDataFormat, &size, &source);
    if (status != noErr) return status;
    const UInt32 channels = source.mChannelsPerFrame;
    if (channels < 1 || channels > 2) return kAudioUnitErr_FormatNotSupported;
    const UInt32 bytes = channels * sizeof(int16_t);
    AudioStreamBasicDescription pcm {
        44100, kAudioFormatLinearPCM, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        bytes, 1, bytes, channels, 16, 0,
    };
    status = ExtAudioFileSetProperty(ref, kExtAudioFileProperty_ClientDataFormat, sizeof(pcm), &pcm);
    if (status != noErr) return status;
    std::array<int16_t, 8192> block {};
    while (true) {
        UInt32 count = UInt32(block.size() / channels);
        AudioBufferList buffer {1, {{channels, UInt32(block.size() * sizeof(int16_t)), block.data()}}};
        status = ExtAudioFileRead(ref, &count, &buffer);
        if (status != noErr) return status;
        if (count == 0) break;
        if (decoded.size() + count > maxFrames) return kAudioUnitErr_TooManyFramesToProcess;
        for (UInt32 frame = 0; frame < count; ++frame) {
            const auto sample = block.data() + frame * channels;
            decoded.push_back({sample[0], sample[channels - 1]});
        }
    }
    return decoded.empty() ? OSStatus(kAudioUnitErr_InvalidPropertyValue) : noErr;
}

struct Note { UInt32 offset; UInt8 pad, strength; };

struct PadVoice {
    std::unique_ptr<RustVoice, decltype(&mpc_a01_delete)> engine {mpc_a01_new(), mpc_a01_delete};
    size_t start = 0, length = 0, remaining = 0;
    double phase = 0;
    Stereo current {}, following {};

    Stereo tick(const Frame* sample) {
        if (!remaining) return {};
        --remaining;
        int32_t values[2] {};
        mpc_a01_next(engine.get(), sample + start, length, values);
        return {float(values[0]) / 8388608.0f, float(values[1]) / 8388608.0f};
    }

    void trigger(const Frame* sample, size_t from, size_t to, UInt8 strength, double ratio) {
        start = from;
        remaining = length = to - from;
        phase = 0;
        mpc_a01_trigger(engine.get(), length, strength);
        if (ratio != 1.0) {
            current = tick(sample);
            following = tick(sample);
        }
    }

    Stereo next(const Frame* sample, double ratio) {
        if (ratio == 1.0) return tick(sample);
        const float weight = float(phase);
        const Stereo output {std::lerp(current[0], following[0], weight),
                             std::lerp(current[1], following[1], weight)};
        phase += ratio;
        while (phase >= 1.0) {
            current = following;
            following = tick(sample);
            phase -= 1.0;
        }
        return output;
    }
};
}

class MPCSampler final : public ausdk::MusicDeviceBase {
public:
    explicit MPCSampler(AudioComponentInstance instance) : MusicDeviceBase(instance, 0, 1) {
        CreateElements();
        for (AudioUnitParameterID id = 0; id < std::size(parameters); id++) {
            Globals()->SetParameter(id, parameters[id].initial);
        }
        NSURL* url = [bundle() URLForResource:@"A01 Probe" withExtension:@"wav"];
        if (url) load(url);
    }

    bool StreamFormatWritable(AudioUnitScope scope, AudioUnitElement bus) override {
        return scope == kAudioUnitScope_Output && bus == 0;
    }
    bool ValidFormat(AudioUnitScope scope, AudioUnitElement bus,
                     const AudioStreamBasicDescription& format) override {
        return format.mChannelsPerFrame == 2 && format.mSampleRate >= 8000 &&
               format.mSampleRate <= 384000 && MusicDeviceBase::ValidFormat(scope, bus, format);
    }
    UInt32 SupportedNumChannels(const AUChannelInfo** result) override {
        static const AUChannelInfo stereo {0, 2};
        if (result) *result = &stereo;
        return 1;
    }
    OSStatus GetParameterInfo(AudioUnitScope scope, AudioUnitParameterID id,
                              AudioUnitParameterInfo& info) override {
        if (scope != kAudioUnitScope_Global || id >= std::size(parameters)) return kAudioUnitErr_InvalidParameter;
        const auto& spec = parameters[id];
        info = {};
        info.unit = spec.unit;
        info.minValue = spec.min;
        info.maxValue = spec.max;
        info.defaultValue = spec.initial;
        info.flags = kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable;
        FillInParameterName(info, CFStringCreateWithCString(nullptr, spec.name, kCFStringEncodingUTF8), true);
        return noErr;
    }
    bool CanScheduleParameters() const noexcept override { return false; }

    OSStatus StartNote(MusicDeviceInstrumentID, MusicDeviceGroupID, NoteInstanceID* instance,
                       UInt32 offset, const MusicDeviceNoteParams& params) override {
        if (!(params.mPitch >= firstNote && params.mPitch < firstNote + padCount) ||
            std::floor(params.mPitch) != params.mPitch ||
            !std::isfinite(params.mVelocity) || params.mVelocity < 1) return noErr;
        if (instance) *instance = NoteInstanceID(params.mPitch);
        return schedule(offset, UInt8(params.mPitch - firstNote), UInt8(std::min(params.mVelocity, 127.0f)));
    }

    OSStatus StopNote(MusicDeviceGroupID, NoteInstanceID, UInt32) override {
        // A01 is a one-shot. Releasing the note leaves the envelope running.
        return noErr;
    }

    OSStatus Reset(AudioUnitScope scope, AudioUnitElement bus) override {
        std::lock_guard lock(renderMutex);
        clearVoice();
        return MusicDeviceBase::Reset(scope, bus);
    }

    OSStatus Render(AudioUnitRenderActionFlags& flags, const AudioTimeStamp&, UInt32 count) override {
        auto& buffers = Output(0).GetBufferList();
        auto* left = static_cast<float*>(buffers.mBuffers[0].mData);
        auto* right = static_cast<float*>(buffers.mBuffers[1].mData);
        auto zero = [&] {
            std::fill_n(left, count, 0);
            std::fill_n(right, count, 0);
            flags |= kAudioUnitRenderAction_OutputIsSilence;
        };

        // Loading and state restore occur off the audio thread. A simultaneous
        // swap can cause a silent block, while rendering never waits for I/O.
        std::unique_lock lock(renderMutex, std::try_to_lock);
        if (!lock || sample.empty()) {
            zero();
            return noErr;
        }
        const double ratio = 44100.0 / Output(0).GetStreamFormat().mSampleRate;
        const auto gain = std::pow(10.0f, normalized(level) / 20.0f);
        const auto position = normalized(pan);
        const auto leftGain = gain * (1.0f - std::max(position, 0.0f));
        const auto rightGain = gain * (1.0f + std::min(position, 0.0f));
        size_t consumed = 0;
        bool audible = false;
        for (UInt32 frame = 0; frame < count; ++frame) {
            while (consumed < noteCount && notes[consumed].offset == frame) {
                trigger(notes[consumed++], ratio);
            }
            Stereo values {};
            for (auto& voice : voices) {
                if (!voice.remaining && voice.current == Stereo {} && voice.following == Stereo {}) continue;
                const auto output = voice.next(sample.data(), ratio);
                values[0] += output[0];
                values[1] += output[1];
            }
            left[frame] = values[0] * leftGain;
            right[frame] = values[1] * rightGain;
            audible |= left[frame] != 0 || right[frame] != 0;
        }
        for (size_t i = consumed; i < noteCount; i++) {
            notes[i].offset -= count;
            notes[i - consumed] = notes[i];
        }
        noteCount -= consumed;
        if (!audible) flags |= kAudioUnitRenderAction_OutputIsSilence;
        else flags &= ~kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    OSStatus GetPropertyInfo(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement bus,
                             UInt32& size, bool& writable) override {
        if (scope == kAudioUnitScope_Global && bus == 0) {
            switch (id) {
                case kAudioUnitProperty_CocoaUI: size = sizeof(AudioUnitCocoaViewInfo); writable = false; return noErr;
                case sampleName: size = sizeof(CFStringRef); writable = false; return noErr;
                case loadFile: size = sizeof(CFURLRef); writable = true; return noErr;
                case audition:
                case auditionPad: size = sizeof(UInt32); writable = true; return noErr;
                case chops: size = sizeof(Chops); writable = true; return noErr;
                case waveform: size = sizeof(Waveform); writable = false; return noErr;
            }
        }
        return MusicDeviceBase::GetPropertyInfo(id, scope, bus, size, writable);
    }

    OSStatus GetProperty(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement bus,
                         void* data) override {
        if (scope == kAudioUnitScope_Global && bus == 0) {
            if (id == kAudioUnitProperty_CocoaUI) {
                auto& view = *static_cast<AudioUnitCocoaViewInfo*>(data);
                view.mCocoaAUViewBundleLocation = (__bridge_retained CFURLRef)[bundle() bundleURL];
                view.mCocoaAUViewClass[0] = CFStringCreateCopy(nullptr, CFSTR("MPC1000A01ViewFactory"));
                return noErr;
            }
            if (id == chops || id == waveform) {
                std::lock_guard lock(renderMutex);
                if (id == chops) *static_cast<Chops*>(data) = layout;
                else *static_cast<Waveform*>(data) = samplePeaks;
                return noErr;
            }
            if (id == sampleName) {
                std::lock_guard lock(renderMutex);
                *static_cast<CFStringRef*>(data) = CFStringCreateCopy(nullptr, (__bridge CFStringRef)name);
                return noErr;
            }
        }
        return MusicDeviceBase::GetProperty(id, scope, bus, data);
    }

    OSStatus SetProperty(AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement bus,
                         const void* data, UInt32 size) override {
        if (scope == kAudioUnitScope_Global && bus == 0) {
            if (id == loadFile && size == sizeof(CFURLRef)) {
                auto url = *static_cast<const CFURLRef*>(data);
                if (!url || CFGetTypeID(url) != CFURLGetTypeID()) return kAudioUnitErr_InvalidPropertyValue;
                return load((__bridge NSURL*)url);
            }
            if (id == audition && size == sizeof(UInt32)) {
                const auto strength = *static_cast<const UInt32*>(data);
                if (strength > 127) return kAudioUnitErr_InvalidPropertyValue;
                return schedule(0, 0, UInt8(strength), true);
            }
            if (id == auditionPad && size == sizeof(UInt32)) {
                const auto pad = *static_cast<const UInt32*>(data);
                if (pad >= padCount) return kAudioUnitErr_InvalidPropertyValue;
                return schedule(0, UInt8(pad), 100, true);
            }
            if (id == chops && size == sizeof(Chops)) {
                const auto& proposed = *static_cast<const Chops*>(data);
                {
                    std::lock_guard lock(renderMutex);
                    if (proposed.frames != sample.size() || !proposed.isValid()) return kAudioUnitErr_InvalidPropertyValue;
                    layout = proposed;
                }
                PropertyChanged(kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0);
                return noErr;
            }
        }
        return MusicDeviceBase::SetProperty(id, scope, bus, data, size);
    }

    OSStatus SaveState(CFPropertyListRef* data) override {
        auto status = MusicDeviceBase::SaveState(data);
        if (status != noErr) return status;
        NSMutableDictionary* state = [(__bridge_transfer NSDictionary*)*data mutableCopy];
        std::vector<Frame> pcmSnapshot;
        {
            std::lock_guard lock(renderMutex);
            pcmSnapshot = sample;
            state[@"A01Name"] = name;
            state[@"A01ChopsV1"] = [NSData dataWithBytes:&layout length:sizeof(layout)];
        }
        state[@"A01PCM16"] = [NSData dataWithBytes:pcmSnapshot.data() length:pcmSnapshot.size() * sizeof(Frame)];
        *data = (__bridge_retained CFPropertyListRef)state;
        return noErr;
    }

    OSStatus RestoreState(CFPropertyListRef data) override {
        if (!data || CFGetTypeID(data) != CFDictionaryGetTypeID()) return kAudioUnitErr_InvalidPropertyValue;
        NSDictionary* state = (__bridge NSDictionary*)data;
        NSData* pcm = state[@"A01PCM16"];
        std::vector<Frame> restored;
        if (pcm) {
            if (![pcm isKindOfClass:NSData.class] || pcm.length > maxFrames * sizeof(Frame) ||
                pcm.length % sizeof(Frame)) return kAudioUnitErr_InvalidPropertyValue;
            restored.resize(pcm.length / sizeof(Frame));
            if (pcm.length) [pcm getBytes:restored.data() length:pcm.length];
        }
        Chops restoredLayout(UInt32(restored.size()));
        NSData* savedChops = state[@"A01ChopsV1"];
        if (savedChops) {
            if (![savedChops isKindOfClass:NSData.class] || savedChops.length != sizeof(Chops)) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
            [savedChops getBytes:&restoredLayout length:sizeof(restoredLayout)];
            if (restoredLayout.frames != restored.size() || !restoredLayout.isValid()) {
                return kAudioUnitErr_InvalidPropertyValue;
            }
        }
        const auto status = MusicDeviceBase::RestoreState(data);
        if (status != noErr || !pcm) return status;
        NSString* savedName = state[@"A01Name"];
        replace(std::move(restored), [savedName isKindOfClass:NSString.class] ? savedName : @"Restored sample", restoredLayout);
        return noErr;
    }

private:
    std::mutex renderMutex;
    std::vector<Frame> sample;
    __strong NSString* name = @"No sample loaded";
    std::array<Note, 256> notes {};
    size_t noteCount = 0;
    std::array<PadVoice, padCount> voices;
    Chops layout;
    Waveform samplePeaks {};

    OSStatus schedule(UInt32 offset, UInt8 pad, UInt8 strength, bool fromEditor = false) {
        std::unique_lock lock(renderMutex, std::defer_lock);
        if (fromEditor) lock.lock();
        else if (!lock.try_lock()) return kAudioUnitErr_CannotDoInCurrentContext;
        if (noteCount == notes.size()) return kAudioUnitErr_CannotDoInCurrentContext;
        auto n = noteCount++;
        while (n > 0 && notes[n - 1].offset > offset) {
            notes[n] = notes[n - 1];
            --n;
        }
        notes[n] = {offset, pad, strength};
        return noErr;
    }

    float normalized(Parameter parameter) {
        const auto value = GetParameterRT(parameter);
        const auto& spec = parameters[parameter];
        return std::isfinite(value) ? std::clamp(value, spec.min, spec.max) : spec.initial;
    }

    void clearVoice() {
        noteCount = 0;
        for (auto& voice : voices) {
            voice.remaining = 0;
            voice.current = voice.following = {};
        }
    }

    void trigger(const Note& note, double ratio) {
        const auto assignment = layout.assignments[note.pad];
        if (!assignment && note.pad != 0) return;
        const size_t start = assignment ? layout.positions[assignment - 1] : 0;
        const size_t end = assignment ? layout.positions[assignment] : sample.size();
        const auto boundedStart = std::max(start, size_t(normalized(trimStart) * sample.size() / 100.0));
        const auto boundedEnd = std::min(end, size_t(normalized(trimEnd) * sample.size() / 100.0));
        if (boundedStart >= boundedEnd) return;
        voices[note.pad].trigger(sample.data(), boundedStart, boundedEnd, note.strength, ratio);
    }

    OSStatus load(NSURL* url) {
        std::vector<Frame> decoded;
        const auto status = readSample(url, decoded);
        if (status == noErr) {
            const Chops newLayout(UInt32(decoded.size()));
            replace(std::move(decoded), url.lastPathComponent ?: @"Imported sample", newLayout);
            SetParameter(trimStart, kAudioUnitScope_Global, 0, 0, 0);
            SetParameter(trimEnd, kAudioUnitScope_Global, 0, 100, 0);
            PropertyChanged(kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0);
        }
        return status;
    }

    void replace(std::vector<Frame>&& decoded, NSString* title, const Chops& restoredLayout) {
        const auto newPeaks = peaks(decoded);
        std::lock_guard lock(renderMutex);
        sample.swap(decoded);
        name = title;
        layout = restoredLayout;
        samplePeaks = newPeaks;
        clearVoice();
    }
};

AUSDK_COMPONENT_ENTRY(ausdk::AUMusicDeviceFactory, MPCSampler)

@interface MPCWaveformView : NSView {
@public
    Waveform peaks;
    Chops layout;
}
@property(copy) void (^editMarker)(CGFloat fraction, BOOL remove);
@property(copy) BOOL (^importAudio)(NSURL* url);
@property(copy) BOOL (^canStartDrop)(void);
@property(copy) void (^showStatus)(NSString* status);
@property(readonly, getter=isReceivingFile) BOOL receivingFile;
@end

@implementation MPCWaveformView {
    BOOL _dropTarget;
    BOOL _receivingFile;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        NSArray* types = [@[NSPasteboardTypeFileURL, NSPasteboardTypeURL, legacyFileList]
            arrayByAddingObjectsFromArray:NSFilePromiseReceiver.readableDraggedTypes];
        [self registerForDraggedTypes:types];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)highlightDrop:(BOOL)highlighted {
    if (_dropTarget == highlighted) return;
    _dropTarget = highlighted;
    [self setNeedsDisplay:YES];
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    const auto mask = sender.draggingSourceOperationMask;
    auto operation = NSDragOperationNone;
    NSPasteboard* board = sender.draggingPasteboard;
    const BOOL singleItem = board.pasteboardItems.count <= 1;
    const BOOL hasFile = [board availableTypeFromArray:@[NSPasteboardTypeFileURL, legacyFileList]] != nil;
    const BOOL hasLocalURL = [board availableTypeFromArray:@[NSPasteboardTypeURL]] && droppedFiles(board).count == 1;
    const BOOL hasPromise = [board availableTypeFromArray:NSFilePromiseReceiver.readableDraggedTypes] != nil;
    if (self.canStartDrop && self.canStartDrop() && singleItem && (hasFile || hasLocalURL || hasPromise)) {
        if (mask & NSDragOperationCopy) operation = NSDragOperationCopy;
        else if (mask & NSDragOperationGeneric) operation = NSDragOperationGeneric;
        else if (mask & NSDragOperationLink) operation = NSDragOperationLink;
    }
    [self highlightDrop:operation != NSDragOperationNone];
    return operation;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    [self highlightDrop:NO];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    [self highlightDrop:NO];
    if (!self.canStartDrop || !self.canStartDrop()) return NO;
    NSPasteboard* pasteboard = sender.draggingPasteboard;
    if (pasteboard.pasteboardItems.count > 1) return NO;

    NSArray<NSURL*>* urls = droppedFiles(pasteboard);
    if (urls.count) return urls.count == 1 && self.importAudio(urls.firstObject);

    NSArray<NSFilePromiseReceiver*>* promises = [pasteboard readObjectsForClasses:@[NSFilePromiseReceiver.class] options:nil];
    if (promises.count != 1 || promises.firstObject.fileTypes.count != 1) {
        if (self.showStatus) self.showStatus(@"Drop one audio file at a time.");
        return NO;
    }

    NSURL* destination = [NSFileManager.defaultManager.temporaryDirectory
        URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    if (![NSFileManager.defaultManager createDirectoryAtURL:destination
        withIntermediateDirectories:NO attributes:nil error:nil]) {
        if (self.showStatus) self.showStatus(@"The dropped file could not be received.");
        return NO;
    }

    _receivingFile = YES;
    if (self.showStatus) self.showStatus(@"Receiving audio…");
    __weak MPCWaveformView* weakSelf = self;
    NSFilePromiseReceiver* receiver = promises.firstObject;
    __block NSUInteger pending = 1;
    __block BOOL singleFile = YES;
    [receiver receivePromisedFilesAtDestination:destination options:@{} operationQueue:NSOperationQueue.mainQueue
        reader:^(NSURL* url, NSError* error) {
            MPCWaveformView* view = weakSelf;
            if (singleFile && !error) {
                if (view.importAudio) view.importAudio(url);
            } else if (view.showStatus) {
                view.showStatus(singleFile ? @"The dropped file could not be received." : @"Drop one audio file at a time.");
            }
            if (--pending == 0) {
                if (view) view->_receivingFile = NO;
                [NSFileManager.defaultManager removeItemAtURL:destination error:nil];
            }
        }];
    pending = std::max(NSUInteger(1), receiver.fileNames.count);
    singleFile = pending == 1;
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    const auto rect = self.bounds;
    [[NSColor colorWithSRGBRed:.06 green:.08 blue:.08 alpha:1] setFill];
    NSRectFill(rect);
    const auto middle = NSMidY(rect);
    auto* wave = [NSBezierPath bezierPath];
    for (size_t i = 0; i < peaks.size(); ++i) {
        const auto x = (i + .5) * NSWidth(rect) / peaks.size();
        const auto height = std::max(0.5, peaks[i] * (middle - 9));
        [wave moveToPoint:NSMakePoint(x, middle - height)];
        [wave lineToPoint:NSMakePoint(x, middle + height)];
    }
    [[NSColor colorWithSRGBRed:.36 green:.69 blue:.58 alpha:1] setStroke];
    [wave stroke];
    if (_dropTarget) {
        [NSColor.systemOrangeColor setStroke];
        auto* outline = [NSBezierPath bezierPathWithRect:NSInsetRect(rect, 1, 1)];
        outline.lineWidth = 2;
        [outline stroke];
    }
    if (!layout.frames) return;
    NSDictionary* attributes = @{
        NSForegroundColorAttributeName: NSColor.systemOrangeColor,
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium]
    };
    for (UInt32 i = 0; i < layout.count; ++i) {
        const auto x = double(layout.positions[i]) / layout.frames * NSWidth(rect);
        [NSColor.systemOrangeColor setStroke];
        [NSBezierPath strokeLineFromPoint:NSMakePoint(x + .5, 0) toPoint:NSMakePoint(x + .5, NSHeight(rect))];
        [[NSString stringWithFormat:@"%02u", i + 1] drawAtPoint:NSMakePoint(x + 4, 4) withAttributes:attributes];
    }
}

- (void)mouseDown:(NSEvent*)event {
    const auto point = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.editMarker) self.editMarker(point.x / NSWidth(self.bounds), (event.modifierFlags & NSEventModifierFlagOption) != 0);
}

- (void)rightMouseDown:(NSEvent*)event {
    const auto point = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.editMarker) self.editMarker(point.x / NSWidth(self.bounds), YES);
}
@end

@interface MPC1000A01View : NSView
- (instancetype)initWithUnit:(AudioUnit)unit;
@end

@implementation MPC1000A01View {
    AudioUnit _unit;
    NSTextField* _sample;
    NSTextField* _status;
    NSMutableArray<NSSlider*>* _sliders;
    MPCWaveformView* _wave;
    MPCWaveformView* _floatingWave;
    NSPanel* _wavePanel;
    NSTextField* _floatingStatus;
    NSPopUpButton* _division;
    NSPopUpButton* _assignment;
    NSMutableArray<NSButton*>* _pads;
    UInt32 _selectedPad;
}
- (instancetype)initWithUnit:(AudioUnit)unit {
    self = [super initWithFrame:NSMakeRect(0, 0, 680, 652)];
    if (!self) return nil;
    _unit = unit;
    self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor colorWithSRGBRed:.09 green:.11 blue:.10 alpha:1].CGColor;

    NSStackView* layout = [[NSStackView alloc] init];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 9;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:layout];
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:24],
        [layout.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-24],
        [layout.topAnchor constraintEqualToAnchor:self.topAnchor constant:22],
    ]];

    NSTextField* title = [NSTextField labelWithString:@"MPC1000 A01"];
    title.font = [NSFont systemFontOfSize:30 weight:NSFontWeightSemibold];
    [layout addArrangedSubview:title];
    _sample = [NSTextField labelWithString:@""];
    _sample.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [layout addArrangedSubview:_sample];
    [_sample.widthAnchor constraintLessThanOrEqualToAnchor:layout.widthAnchor].active = YES;

    NSButton* open = [NSButton buttonWithTitle:@"Load Audio…" target:self action:@selector(loadSample:)];
    NSButton* hit = [NSButton buttonWithTitle:@"▶  Play A01" target:self action:@selector(playPad:)];
    NSButton* floatWave = [NSButton buttonWithTitle:@"Float Waveform" target:self action:@selector(floatWaveform:)];
    NSStackView* actions = [NSStackView stackViewWithViews:@[open, hit, floatWave]];
    actions.spacing = 10;
    [layout addArrangedSubview:actions];

    _wave = [[MPCWaveformView alloc] initWithFrame:NSZeroRect];
    _wave.accessibilityLabel = @"Sample waveform, audio drop target, and slice markers";
    [_wave.heightAnchor constraintEqualToConstant:114].active = YES;
    [layout addArrangedSubview:_wave];
    [_wave.widthAnchor constraintEqualToAnchor:layout.widthAnchor].active = YES;
    [self connectWaveform:_wave];
    [layout addArrangedSubview:[NSTextField labelWithString:@"Drop audio here. Click to split. Option-click to remove a marker."]];

    _division = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_division addItemsWithTitles:@[@"2 slices", @"4 slices", @"8 slices", @"16 slices"]];
    [_division selectItemAtIndex:2];
    _division.accessibilityLabel = @"Number of equal slices";
    NSButton* divide = [NSButton buttonWithTitle:@"Equal Slices" target:self action:@selector(divide:)];
    NSButton* assign = [NSButton buttonWithTitle:@"Assign in Order" target:self action:@selector(assignInOrder:)];
    [layout addArrangedSubview:[NSStackView stackViewWithViews:@[_division, divide, assign]]];

    _pads = [NSMutableArray arrayWithCapacity:padCount];
    for (UInt32 i = 0; i < padCount; ++i) {
        auto* button = [NSButton buttonWithTitle:@"" target:self action:@selector(selectPad:)];
        button.tag = i;
        button.bezelStyle = NSBezelStyleRounded;
        [button.widthAnchor constraintEqualToConstant:74].active = YES;
        [_pads addObject:button];
    }
    for (int row = 1; row >= 0; --row) {
        auto* padRow = [NSStackView stackViewWithViews:[_pads subarrayWithRange:NSMakeRange(row * 8, 8)]];
        padRow.spacing = 4;
        [layout addArrangedSubview:padRow];
    }
    _assignment = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _assignment.target = self;
    _assignment.action = @selector(changeAssignment:);
    _assignment.accessibilityLabel = @"Selected pad assignment";
    [layout addArrangedSubview:[NSStackView stackViewWithViews:@[
        [NSTextField labelWithString:@"Selected pad"], _assignment,
        [NSTextField labelWithString:@"Pads A01–A16 use MIDI notes 36–51."]]]];

    _sliders = [NSMutableArray array];
    for (NSInteger i = 0; i < NSInteger(std::size(parameters)); i++) {
        const auto& spec = parameters[i];
        NSTextField* label = [NSTextField labelWithString:[NSString stringWithUTF8String:spec.name]];
        [label.widthAnchor constraintEqualToConstant:92].active = YES;
        NSSlider* slider = [NSSlider sliderWithValue:spec.initial minValue:spec.min maxValue:spec.max
                                              target:self action:@selector(changeParameter:)];
        slider.tag = i;
        slider.accessibilityLabel = label.stringValue;
        [slider.widthAnchor constraintEqualToConstant:255].active = YES;
        [_sliders addObject:slider];
        [layout addArrangedSubview:[NSStackView stackViewWithViews:@[label, slider]]];
    }
    [layout addArrangedSubview:[NSTextField labelWithString:@"Play A01 or click a pad to audition. Trim applies to all pads."]];
    _status = [NSTextField labelWithString:@""];
    _status.textColor = NSColor.secondaryLabelColor;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    [layout addArrangedSubview:_status];
    [_status.widthAnchor constraintLessThanOrEqualToAnchor:layout.widthAnchor].active = YES;
    [self refresh];
    return self;
}

- (void)connectWaveform:(MPCWaveformView*)wave {
    __weak MPC1000A01View* weakSelf = self;
    wave.editMarker = ^(CGFloat fraction, BOOL remove) { [weakSelf editMarker:fraction remove:remove]; };
    wave.importAudio = ^BOOL(NSURL* url) { return [weakSelf importAudio:url]; };
    wave.canStartDrop = ^BOOL { return [weakSelf canStartDrop]; };
    wave.showStatus = ^(NSString* status) { [weakSelf showStatus:status]; };
}

- (void)dealloc {
    [_wavePanel orderOut:nil];
}

- (void)floatWaveform:(id)sender {
    if (!_wavePanel) {
        _wavePanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 500, 172)
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
            backing:NSBackingStoreBuffered defer:NO];
        _wavePanel.title = @"MPC1000 Waveform";
        _wavePanel.floatingPanel = YES;
        _wavePanel.hidesOnDeactivate = NO;
        _wavePanel.releasedWhenClosed = NO;
        _wavePanel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        _wavePanel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary;
        NSView* content = _wavePanel.contentView;
        _floatingWave = [[MPCWaveformView alloc] initWithFrame:NSMakeRect(12, 42, 476, 118)];
        _floatingWave.accessibilityLabel = @"Floating sample waveform and audio drop target";
        [content addSubview:_floatingWave];
        [self connectWaveform:_floatingWave];
        _floatingStatus = [NSTextField labelWithString:@""];
        _floatingStatus.frame = NSMakeRect(12, 10, 476, 22);
        _floatingStatus.lineBreakMode = NSLineBreakByTruncatingTail;
        [content addSubview:_floatingStatus];
        [_wavePanel center];
    }
    _floatingWave->layout = _wave->layout;
    _floatingWave->peaks = _wave->peaks;
    [_floatingWave setNeedsDisplay:YES];
    _floatingStatus.stringValue = _sample.stringValue;
    [_wavePanel makeKeyAndOrderFront:nil];
}

- (void)refresh {
    CFStringRef title = nullptr;
    UInt32 size = sizeof(title);
    if (AudioUnitGetProperty(_unit, sampleName, kAudioUnitScope_Global, 0, &title, &size) == noErr && title) {
        _sample.stringValue = CFBridgingRelease(title);
    }
    UInt32 waveSize = sizeof(Waveform);
    AudioUnitGetProperty(_unit, waveform, kAudioUnitScope_Global, 0, &_wave->peaks, &waveSize);
    if (_floatingWave) _floatingWave->peaks = _wave->peaks;
    [self refreshChops];
    for (NSSlider* slider in _sliders) {
        AudioUnitParameterValue value = 0;
        if (AudioUnitGetParameter(_unit, UInt32(slider.tag), kAudioUnitScope_Global, 0, &value) == noErr) {
            slider.floatValue = value;
        }
    }
}

- (void)refreshChops {
    UInt32 size = sizeof(Chops);
    if (AudioUnitGetProperty(_unit, chops, kAudioUnitScope_Global, 0, &_wave->layout, &size) != noErr) return;
    [_wave setNeedsDisplay:YES];
    if (_floatingWave) {
        _floatingWave->layout = _wave->layout;
        [_floatingWave setNeedsDisplay:YES];
    }
    const auto& current = _wave->layout;
    [_assignment removeAllItems];
    [_assignment addItemWithTitle:_selectedPad == 0 ? @"Whole sample" : @"Unassigned"];
    for (UInt32 slice = 1; slice <= current.count; ++slice) {
        [_assignment addItemWithTitle:[NSString stringWithFormat:@"Slice %02u", slice]];
    }
    [_assignment selectItemAtIndex:current.assignments[_selectedPad]];
    for (UInt32 pad = 0; pad < padCount; ++pad) {
        const auto slice = current.assignments[pad];
        auto* button = _pads[pad];
        NSString* tag = slice ? [NSString stringWithFormat:@"%02u", slice] : (pad ? @"–" : @"All");
        button.title = [NSString stringWithFormat:@"A%02u · %@", pad + 1, tag];
        button.toolTip = [NSString stringWithFormat:@"A%02u, %@, MIDI %u", pad + 1,
                          slice ? [NSString stringWithFormat:@"Slice %u", slice] : (pad ? @"Unassigned" : @"Whole sample"),
                          pad + firstNote];
        button.contentTintColor = pad == _selectedPad ? NSColor.systemOrangeColor : nil;
    }
}

- (void)writeChops:(const Chops&)proposed {
    const auto status = AudioUnitSetProperty(_unit, chops, kAudioUnitScope_Global, 0, &proposed, sizeof(proposed));
    _status.stringValue = status == noErr ? @"" : @"The slice map could not be applied.";
    [self refreshChops];
}

- (void)editMarker:(CGFloat)fraction remove:(BOOL)remove {
    auto map = _wave->layout;
    if (map.frames < 2) return;
    const auto frame = UInt32(std::lround(std::clamp(double(fraction), 0.0, 1.0) * map.frames));
    auto point = std::lower_bound(map.positions.begin(), map.positions.begin() + map.count + 1, frame);
    UInt32 index = UInt32(point - map.positions.begin());
    if (remove) {
        if (map.count == 1) return;
        index = std::clamp(index, 1u, map.count - 1);
        const auto distance = [&](UInt32 marker) { return std::abs(double(map.positions[marker]) - frame); };
        if (index > 1 && distance(index - 1) < distance(index)) --index;
        if (distance(index) * NSWidth(_wave.bounds) > 12.0 * map.frames) return;
        std::move(map.positions.begin() + index + 1, map.positions.begin() + map.count + 1,
                  map.positions.begin() + index);
        --map.count;
        for (auto& slice : map.assignments) if (slice > index) --slice;
    } else {
        if (map.count >= padCount || !index || *point == frame) return;
        std::move_backward(point, map.positions.begin() + map.count + 1, map.positions.begin() + map.count + 2);
        *point = frame;
        ++map.count;
        for (auto& slice : map.assignments) if (slice > index) ++slice;
    }
    [self writeChops:map];
}

- (void)divide:(id)sender {
    auto map = _wave->layout;
    if (!map.frames) return;
    map.count = std::min(2u << UInt32(_division.indexOfSelectedItem), map.frames);
    map.positions = {};
    map.assignments = {};
    for (UInt32 i = 1; i <= map.count; ++i) map.positions[i] = UInt32(UInt64(i) * map.frames / map.count);
    [self writeChops:map];
}

- (void)assignInOrder:(id)sender {
    auto map = _wave->layout;
    for (UInt32 pad = 0; pad < padCount; ++pad) map.assignments[pad] = pad < map.count ? pad + 1 : 0;
    [self writeChops:map];
}

- (void)selectPad:(NSButton*)sender {
    _selectedPad = UInt32(sender.tag);
    [self refreshChops];
    AudioUnitSetProperty(_unit, auditionPad, kAudioUnitScope_Global, 0, &_selectedPad, sizeof(_selectedPad));
}

- (void)changeAssignment:(NSPopUpButton*)sender {
    auto map = _wave->layout;
    map.assignments[_selectedPad] = UInt32(sender.indexOfSelectedItem);
    [self writeChops:map];
}

- (void)showStatus:(NSString*)status {
    _status.stringValue = status;
    _floatingStatus.stringValue = status.length ? status : _sample.stringValue;
}

- (BOOL)importAudio:(NSURL*)audioURL {
    if (!audioURL.isFileURL) return NO;
    const BOOL scoped = [audioURL startAccessingSecurityScopedResource];
    CFURLRef url = (__bridge CFURLRef)audioURL;
    const auto status = AudioUnitSetProperty(_unit, loadFile, kAudioUnitScope_Global, 0, &url, sizeof(url));
    if (scoped) [audioURL stopAccessingSecurityScopedResource];
    if (status == noErr) {
        _selectedPad = 0;
        [self refresh];
        [self showStatus:@"Sample loaded. Click the waveform to start chopping."];
        return YES;
    }
    if (status == kAudioUnitErr_TooManyFramesToProcess) {
        [self showStatus:@"That sample exceeds the 60-second limit."];
    } else {
        [self showStatus:@"Choose a readable mono or stereo audio file, such as WAV, AIFF, FLAC or MP3."];
    }
    return NO;
}

- (BOOL)canStartDrop {
    return !_wave.isReceivingFile && !_floatingWave.isReceivingFile;
}

- (void)loadSample:(id)sender {
    if (![self canStartDrop]) return;
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.allowedContentTypes = @[UTTypeAudio];
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    void (^load)(NSModalResponse) = ^(NSModalResponse answer) {
        if (answer == NSModalResponseOK) [self importAudio:panel.URL];
    };
    if (self.window) [panel beginSheetModalForWindow:self.window completionHandler:load];
    else [panel beginWithCompletionHandler:load];
}

- (void)playPad:(id)sender {
    const UInt32 strength = 100;
    AudioUnitSetProperty(_unit, audition, kAudioUnitScope_Global, 0, &strength, sizeof(strength));
}

- (void)changeParameter:(NSSlider*)slider {
    const auto id = UInt32(slider.tag);
    AudioUnitSetParameter(_unit, id, kAudioUnitScope_Global, 0, slider.floatValue, 0);
    AudioUnitParameter parameter {_unit, id, kAudioUnitScope_Global, 0};
    AUParameterListenerNotify(nullptr, nullptr, &parameter);
}
@end

@implementation MPC1000A01ViewFactory
- (unsigned)interfaceVersion { return 0; }
- (NSString*)description { return @"MPC1000 A01"; }
- (NSView*)uiViewForAudioUnit:(AudioUnit)unit withSize:(NSSize)size {
    return [[MPC1000A01View alloc] initWithUnit:unit];
}
@end
