// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Tomas Laurenzo

#include "render/MetalSceneComponent.h"

#include "core/Random.h"
#include "render/CameraController.h"
#include "render/FrameResourcePool.h"
#include "render/NoteHistory.h"
#include "render/TrailHistory.h"

#include <BinaryData.h>

#import <CoreText/CoreText.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <simd/simd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <limits>
#include <string>
#include <unordered_map>
#include <vector>

namespace threebs {
namespace {

constexpr std::size_t trailCapacity = 4096;
constexpr std::size_t trailRenderCapacity = 8192;
constexpr std::size_t framesInFlight = 3;
constexpr std::size_t generatedStarCount = 12000;
constexpr std::size_t noteHistoryCapacity = 32;
constexpr std::size_t overlayInstanceCapacity = 512;
constexpr std::size_t glyphInstanceCapacity = 1024;
constexpr double noteHistorySeconds = 6.0;
constexpr double minimumNoteDisplaySeconds = 0.08;

// Monospace glyph atlas: printable ASCII 32..126 laid out in a fixed grid.
constexpr NSUInteger glyphAtlasColumns = 16;
constexpr NSUInteger glyphAtlasRows = 6;
constexpr NSUInteger glyphCellWidth = 18;
constexpr NSUInteger glyphCellHeight = 30;

void writeMetalDiagnostic(const char* stage, NSString* message) noexcept {
    const auto* text = message != nil ? message.UTF8String : "unknown Metal error";
    std::fprintf(stderr, "3bs Metal %s: %s\n", stage, text);
    if (auto* file = std::fopen("/tmp/3bs-metal-errors.log", "a")) {
        std::fprintf(file, "3bs Metal %s: %s\n", stage, text);
        std::fclose(file);
    }
}

struct alignas(16) SceneUniforms {
    simd_float4 cameraPosition{};
    simd_float4 cameraRight{};
    simd_float4 cameraUp{};
    simd_float4 cameraForward{};
    simd_float4 viewportTime{};
    simd_float4 renderSettings{};
};

struct alignas(16) SphereVertex { simd_float4 position{}; };

struct alignas(16) PlanetInstance {
    simd_float4 centerRadius{};
    simd_float4 colour0{};
    simd_float4 colour1{};
    simd_float4 colour2{};
    simd_float4 colour3{};
    simd_float4 style0{};
    simd_float4 style1{};
};

struct alignas(16) StarInstance {
    simd_float4 directionMagnitude{};
    simd_float4 colourKind{};
};

struct alignas(16) TrailVertex {
    simd_float4 previousSide{};
    simd_float4 currentAge{};
    simd_float4 nextWidth{};
    simd_float4 colour{};
};

struct alignas(16) PostUniforms {
    simd_float2 texel{};
    simd_float2 direction{};
    float bloom{};
    simd_float3 padding{};
};

struct alignas(16) OverlayInstance {
    simd_float4 bounds{};
    simd_float4 colour{};
};

struct alignas(16) GlyphInstance {
    simd_float4 bounds{};
    simd_float4 uvRect{};
    simd_float4 colour{};
};

struct FrameResources {
    id<MTLBuffer> planets{nil};
    id<MTLBuffer> clouds{nil};
    id<MTLBuffer> atmospheres{nil};
    id<MTLBuffer> trails{nil};
    id<MTLBuffer> overlays{nil};
    id<MTLBuffer> glyphs{nil};

    bool ready() const noexcept {
        return planets != nil && clouds != nil && atmospheres != nil
            && trails != nil && overlays != nil && glyphs != nil;
    }
    void release() noexcept {
        [planets release];
        [clouds release];
        [atmospheres release];
        [trails release];
        [overlays release];
        [glyphs release];
    }
};

id<MTLBuffer> makeSharedBuffer(id<MTLDevice> device, std::size_t size, const void* bytes,
                               int failureIndex, int& allocationIndex) {
    if (allocationIndex++ == failureIndex)
        return nil;
    auto buffer = [device newBufferWithLength:size options:MTLResourceStorageModeShared];
    if (buffer != nil && bytes != nullptr)
        std::memcpy(buffer.contents, bytes, size);
    return buffer;
}

struct NotePaneLayout {
    double left{};
    double top{};
    double width{};
    double height{};
    double buttonSize{};
    double minimizeX{};
    double minimizeY{};
    double styleX{};
    double styleY{};
};

NotePaneLayout computeNotePaneLayout(NotePaneStyle style, bool minimized, double viewWidth,
                                     double viewHeight, double scale) noexcept {
    NotePaneLayout layout;
    const double inset = 16.0 * scale;
    if (minimized) {
        layout.width = 42.0 * scale;
        layout.height = 42.0 * scale;
    } else if (style == NotePaneStyle::Vertical) {
        layout.width = 196.0 * scale;
        layout.height = 320.0 * scale;
    } else {
        layout.width = 310.0 * scale;
        layout.height = 150.0 * scale;
    }
    layout.left = viewWidth - inset - layout.width;
    layout.top = viewHeight - inset - layout.height;
    layout.buttonSize = 23.0 * scale;
    layout.minimizeX = layout.left + layout.width - 30.0 * scale;
    layout.minimizeY = layout.top + 3.0 * scale;
    layout.styleX = layout.left + layout.width - 58.0 * scale;
    layout.styleY = layout.top + 3.0 * scale;
    return layout;
}

void formatNoteName(std::uint8_t note, char out[4]) noexcept {
    static const char* const names[12] = {"C ", "C#", "D ", "D#", "E ", "F ",
                                          "F#", "G ", "G#", "A ", "A#", "B "};
    const int pitchClass = note % 12;
    const int octave = std::clamp(note / 12 - 1, 0, 9);
    out[0] = names[pitchClass][0];
    out[1] = names[pitchClass][1] == ' ' ? '-' : names[pitchClass][1];
    out[2] = static_cast<char>('0' + octave);
    out[3] = '\0';
}

simd_float4 vector(Vec3 value, float w = 0.0F) noexcept {
    return {static_cast<float>(value.x), static_cast<float>(value.y), static_cast<float>(value.z), w};
}

simd_float4 colour(Colour3 value, float alpha = 1.0F) noexcept {
    return {value.r, value.g, value.b, alpha};
}

std::vector<SphereVertex> makeIcosphere(std::vector<std::uint32_t>& indices, int subdivisions) {
    constexpr float golden = 1.6180339887498948482F;
    std::vector<simd_float3> positions{
        simd_make_float3(-1.0F, golden, 0.0F), simd_make_float3(1.0F, golden, 0.0F),
        simd_make_float3(-1.0F, -golden, 0.0F), simd_make_float3(1.0F, -golden, 0.0F),
        simd_make_float3(0.0F, -1.0F, golden), simd_make_float3(0.0F, 1.0F, golden),
        simd_make_float3(0.0F, -1.0F, -golden), simd_make_float3(0.0F, 1.0F, -golden),
        simd_make_float3(golden, 0.0F, -1.0F), simd_make_float3(golden, 0.0F, 1.0F),
        simd_make_float3(-golden, 0.0F, -1.0F), simd_make_float3(-golden, 0.0F, 1.0F)};
    for (auto& position : positions)
        position = simd_normalize(position);
    indices = {
        0,11,5, 0,5,1, 0,1,7, 0,7,10, 0,10,11,
        1,5,9, 5,11,4, 11,10,2, 10,7,6, 7,1,8,
        3,9,4, 3,4,2, 3,2,6, 3,6,8, 3,8,9,
        4,9,5, 2,4,11, 6,2,10, 8,6,7, 9,8,1};

    for (int level = 0; level < subdivisions; ++level) {
        std::unordered_map<std::uint64_t, std::uint32_t> midpointCache;
        std::vector<std::uint32_t> refined;
        refined.reserve(indices.size() * 4U);
        auto midpoint = [&](std::uint32_t first, std::uint32_t second) {
            const auto low = std::min(first, second);
            const auto high = std::max(first, second);
            const auto key = (static_cast<std::uint64_t>(low) << 32U) | high;
            if (const auto found = midpointCache.find(key); found != midpointCache.end())
                return found->second;
            const auto index = static_cast<std::uint32_t>(positions.size());
            positions.push_back(simd_normalize(positions[first] + positions[second]));
            midpointCache.emplace(key, index);
            return index;
        };
        for (std::size_t index = 0; index < indices.size(); index += 3U) {
            const auto a = indices[index];
            const auto b = indices[index + 1U];
            const auto c = indices[index + 2U];
            const auto ab = midpoint(a, b);
            const auto bc = midpoint(b, c);
            const auto ca = midpoint(c, a);
            refined.insert(refined.end(), {a, ab, ca, b, bc, ab, c, ca, bc, ab, bc, ca});
        }
        indices = std::move(refined);
    }

    std::vector<SphereVertex> result;
    result.reserve(positions.size());
    for (const auto position : positions)
        result.push_back({{position.x, position.y, position.z, 1.0F}});
    return result;
}

simd_float3 starColour(float colourIndex) noexcept {
    const auto amount = std::clamp((colourIndex + 0.4F) / 2.4F, 0.0F, 1.0F);
    const simd_float3 blue{0.58F, 0.72F, 1.0F};
    const simd_float3 white{1.0F, 0.96F, 0.88F};
    const simd_float3 amber{1.0F, 0.55F, 0.25F};
    return amount < 0.45F
        ? blue + (white - blue) * (amount / 0.45F)
        : white + (amber - white) * ((amount - 0.45F) / 0.55F);
}

std::vector<StarInstance> makeStars() {
    std::vector<StarInstance> stars;
    stars.reserve(generatedStarCount + 10000U);
    const auto appendCatalogue = [&stars](const char* data, int size) {
        const auto before = stars.size();
        const std::string catalogue(data, static_cast<std::size_t>(size));
        std::size_t lineStart{};
        while (lineStart < catalogue.size()) {
            const auto lineEnd = catalogue.find('\n', lineStart);
            const auto line = catalogue.substr(lineStart, lineEnd - lineStart);
            lineStart = lineEnd == std::string::npos ? catalogue.size() : lineEnd + 1U;
            if (line.empty() || line.front() == '#')
                continue;
            double rightAscension{}, declination{}, magnitude{}, colourIndex{};
            if (std::sscanf(line.c_str(), "%lf,%lf,%lf,%lf", &rightAscension, &declination,
                            &magnitude, &colourIndex) != 4)
                continue;
            constexpr double radians = 3.14159265358979323846 / 180.0;
            const auto ra = rightAscension * 15.0 * radians;
            const auto dec = declination * radians;
            const simd_float3 direction{
                static_cast<float>(std::cos(dec) * std::cos(ra)),
                static_cast<float>(std::sin(dec)),
                static_cast<float>(std::cos(dec) * std::sin(ra))};
            const auto rgb = starColour(static_cast<float>(colourIndex));
            stars.push_back({{direction.x, direction.y, direction.z, static_cast<float>(magnitude)},
                             {rgb.x, rgb.y, rgb.z, 1.0F}});
        }
        return stars.size() - before;
    };
    if (appendCatalogue(ThreeBSAssets::hygv41mag65_csv, ThreeBSAssets::hygv41mag65_csvSize) == 0U)
        appendCatalogue(ThreeBSAssets::brightstars_csv, ThreeBSAssets::brightstars_csvSize);

    Pcg32 random(0x5354415253ULL, 0x334253ULL);
    for (std::size_t index = 0; index < generatedStarCount; ++index) {
        const auto z = random.symmetric();
        const auto angle = random.nextUnit() * 6.2831853071795864769;
        const auto radius = std::sqrt(std::max(0.0, 1.0 - z * z));
        const simd_float3 direction{static_cast<float>(radius * std::cos(angle)),
                                    static_cast<float>(z),
                                    static_cast<float>(radius * std::sin(angle))};
        const auto magnitude = static_cast<float>(6.6 + random.nextUnit() * 3.4);
        const auto rgb = starColour(static_cast<float>(-0.2 + random.nextUnit() * 1.8));
        stars.push_back({{direction.x, direction.y, direction.z, magnitude},
                         {rgb.x, rgb.y, rgb.z, 0.0F}});
    }
    return stars;
}

id<MTLTexture> makeGlyphAtlas(id<MTLDevice> device) {
    const NSUInteger columns = glyphAtlasColumns;
    const NSUInteger rows = glyphAtlasRows;
    const NSUInteger cellWidth = glyphCellWidth;
    const NSUInteger cellHeight = glyphCellHeight;
    const NSUInteger atlasWidth = columns * cellWidth;
    const NSUInteger atlasHeight = rows * cellHeight;
    std::vector<std::uint8_t> pixels(atlasWidth * atlasHeight * 4U, 0);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.data(), atlasWidth, atlasHeight, 8,
                                                 atlasWidth * 4U, space,
                                                 kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (context == nullptr)
        return nil;
    CGContextSetShouldAntialias(context, true);
    CTFontRef font = CTFontCreateWithName(CFSTR("Menlo-Bold"),
                                          static_cast<CGFloat>(cellHeight) * 0.6, nullptr);
    if (font == nullptr)
        font = CTFontCreateWithName(CFSTR("Courier"), static_cast<CGFloat>(cellHeight) * 0.6, nullptr);
    if (font == nullptr) {
        CGContextRelease(context);
        return nil;
    }
    const CGFloat ascent = CTFontGetAscent(font);
    const CGFloat descent = CTFontGetDescent(font);
    CGColorRef white = CGColorCreateGenericRGB(1.0, 1.0, 1.0, 1.0);
    if (white == nullptr) {
        CFRelease(font);
        CGContextRelease(context);
        return nil;
    }
    const void* keys[] = {kCTFontAttributeName, kCTForegroundColorAttributeName};
    const void* values[] = {font, white};
    for (unsigned index = 0; index < 95U; ++index) {
        const unichar character = static_cast<unichar>(32U + index);
        const NSUInteger column = index % columns;
        const NSUInteger row = index / columns;
        const CGFloat cellLeft = static_cast<CGFloat>(column * cellWidth);
        const CGFloat cellBottom = static_cast<CGFloat>(atlasHeight - (row + 1U) * cellHeight);
        CFStringRef string = CFStringCreateWithCharacters(nullptr, &character, 1);
        CFDictionaryRef attributes = CFDictionaryCreate(nullptr, keys, values, 2,
                                                        &kCFTypeDictionaryKeyCallBacks,
                                                        &kCFTypeDictionaryValueCallBacks);
        CFAttributedStringRef attributed = CFAttributedStringCreate(nullptr, string, attributes);
        CTLineRef line = CTLineCreateWithAttributedString(attributed);
        const double width = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
        const CGFloat textX = cellLeft + (static_cast<CGFloat>(cellWidth) - static_cast<CGFloat>(width)) * 0.5;
        const CGFloat textY = cellBottom + (static_cast<CGFloat>(cellHeight) - (ascent + descent)) * 0.5 + descent;
        CGContextSetTextPosition(context, textX, textY);
        CTLineDraw(line, context);
        CFRelease(line);
        CFRelease(attributed);
        CFRelease(attributes);
        CFRelease(string);
    }
    CGColorRelease(white);
    CFRelease(font);
    CGContextRelease(context);
    MTLTextureDescriptor* descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                           width:atlasWidth
                                                          height:atlasHeight
                                                       mipmapped:NO];
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    [texture replaceRegion:MTLRegionMake2D(0, 0, atlasWidth, atlasHeight)
               mipmapLevel:0
                 withBytes:pixels.data()
               bytesPerRow:atlasWidth * 4U];
    return texture;
}

} // namespace
} // namespace threebs

@class ThreeBSMetalDelegate;

@interface ThreeBSMetalView : MTKView {
    NSPoint _mouseDownPoint;
    NSPoint _lastMousePoint;
    BOOL _dragged;
    BOOL _notePaneInteraction;
}
@property(nonatomic, assign) ThreeBSMetalDelegate* sceneDelegate;
@end

@interface ThreeBSMetalDelegate : NSObject <MTKViewDelegate>
- (instancetype)initWithView:(ThreeBSMetalView*)view
                   snapshots:(threebs::SpscQueue<threebs::RenderSnapshot, 64>*)snapshots
                  noteEvents:(threebs::NoteVisualizationQueue*)noteEvents
                       owner:(threebs::MetalSceneComponent*)owner
      failedBufferAllocation:(int)failedBufferAllocation;
- (void)setPresentation:(const threebs::PresentationState&)state;
- (threebs::PresentationState)presentation;
- (void)beginCameraInteraction;
- (void)orbitByX:(double)x y:(double)y width:(double)width;
- (void)zoomBy:(double)delta;
- (void)selectAtX:(double)x y:(double)y width:(double)width height:(double)height;
- (void)resetViewAtX:(double)x y:(double)y width:(double)width height:(double)height;
- (void)finishCameraInteraction;
- (BOOL)notePaneContainsX:(double)x y:(double)y width:(double)width height:(double)height;
- (void)notePaneClickAtX:(double)x y:(double)y width:(double)width height:(double)height;
- (BOOL)isReady;
- (threebs::RendererPerformanceMetrics)performanceMetrics;
- (void)requestFrameCapture;
- (threebs::RendererFrameCapture)frameCapture;
@end

@implementation ThreeBSMetalView
@synthesize sceneDelegate = _sceneDelegate;

- (BOOL)acceptsFirstResponder { return YES; }

- (NSPoint)cameraPoint:(NSEvent*)event {
    const auto local = [self convertPoint:event.locationInWindow fromView:nil];
    return NSMakePoint(local.x, self.bounds.size.height - local.y);
}

- (void)mouseDown:(NSEvent*)event {
    [self.window makeFirstResponder:self];
    _mouseDownPoint = [self cameraPoint:event];
    _lastMousePoint = _mouseDownPoint;
    _dragged = NO;
    _notePaneInteraction = [_sceneDelegate notePaneContainsX:_mouseDownPoint.x
                                                          y:_mouseDownPoint.y
                                                      width:self.bounds.size.width
                                                     height:self.bounds.size.height];
    if (!_notePaneInteraction)
        [_sceneDelegate beginCameraInteraction];
}

- (void)mouseDragged:(NSEvent*)event {
    const auto point = [self cameraPoint:event];
    const auto totalX = point.x - _mouseDownPoint.x;
    const auto totalY = point.y - _mouseDownPoint.y;
    if (!threebs::CameraController::isClick(totalX, totalY))
        _dragged = YES;
    if (_dragged && !_notePaneInteraction)
        [_sceneDelegate orbitByX:point.x - _lastMousePoint.x
                               y:point.y - _lastMousePoint.y
                           width:self.bounds.size.width];
    _lastMousePoint = point;
}

- (void)mouseUp:(NSEvent*)event {
    const auto point = [self cameraPoint:event];
    if (_notePaneInteraction) {
        [_sceneDelegate notePaneClickAtX:point.x y:point.y
                                   width:self.bounds.size.width height:self.bounds.size.height];
        _notePaneInteraction = NO;
        return;
    }
    if (!_dragged) {
        if (event.clickCount >= 2)
            [_sceneDelegate resetViewAtX:point.x y:point.y
                                   width:self.bounds.size.width height:self.bounds.size.height];
        else
            [_sceneDelegate selectAtX:point.x y:point.y
                                width:self.bounds.size.width height:self.bounds.size.height];
    }
    [_sceneDelegate finishCameraInteraction];
}

- (void)scrollWheel:(NSEvent*)event {
    const auto scale = event.hasPreciseScrollingDeltas ? 0.16 : 1.0;
    [_sceneDelegate zoomBy:event.scrollingDeltaY * scale];
    if (!event.hasPreciseScrollingDeltas || event.phase == NSEventPhaseEnded
        || event.momentumPhase == NSEventPhaseEnded)
        [_sceneDelegate finishCameraInteraction];
}
@end

@implementation ThreeBSMetalDelegate {
    id<MTLDevice> _device;
    id<MTLCommandQueue> _queue;
    id<MTLRenderPipelineState> _backgroundPipeline;
    id<MTLRenderPipelineState> _starPipeline;
    id<MTLRenderPipelineState> _trailPipeline;
    id<MTLRenderPipelineState> _planetDepthClearPipeline;
    id<MTLRenderPipelineState> _planetPipeline;
    id<MTLRenderPipelineState> _cloudPipeline;
    id<MTLRenderPipelineState> _atmospherePipeline;
    id<MTLRenderPipelineState> _bloomExtractPipeline;
    id<MTLRenderPipelineState> _blurPipeline;
    id<MTLRenderPipelineState> _compositePipeline;
    id<MTLRenderPipelineState> _overlayPipeline;
    id<MTLRenderPipelineState> _glyphPipeline;
    id<MTLTexture> _glyphAtlas;
    id<MTLDepthStencilState> _depthWrite;
    id<MTLDepthStencilState> _depthRead;
    id<MTLDepthStencilState> _depthNone;
    id<MTLDepthStencilState> _depthClear;
    id<MTLBuffer> _sphereVertices;
    id<MTLBuffer> _sphereIndices;
    id<MTLBuffer> _starInstances;
    std::array<threebs::FrameResources, threebs::framesInFlight> _frames;
    threebs::FrameResourcePool<threebs::framesInFlight> _frameOwnership;
    id<MTLTexture> _sceneTexture;
    id<MTLTexture> _depthTexture;
    id<MTLTexture> _bloomA;
    id<MTLTexture> _bloomB;
    threebs::SpscQueue<threebs::RenderSnapshot, 64>* _snapshots;
    threebs::NoteVisualizationQueue* _noteEvents;
    threebs::MetalSceneComponent* _owner;
    threebs::PresentationState _presentation;
    threebs::CameraState _hostCamera;
    threebs::CameraController _camera;
    threebs::RenderSnapshot _latest;
    std::array<threebs::TrailHistory<threebs::trailCapacity>, threebs::bodyCount> _trails;
    std::array<threebs::PlanetVisualStyle, threebs::bodyCount> _styles;
    std::array<threebs::TrailVertex, threebs::trailRenderCapacity * threebs::bodyCount * 2U> _trailStaging;
    std::array<threebs::TrailHistory<threebs::trailCapacity>::Sample, threebs::trailRenderCapacity> _trailSamples;
    threebs::NoteHistory<threebs::noteHistoryCapacity> _noteHistory;
    std::array<threebs::OverlayInstance, threebs::overlayInstanceCapacity> _overlayStaging;
    std::array<threebs::GlyphInstance, threebs::glyphInstanceCapacity> _glyphStaging;
    std::size_t _sphereIndexCount;
    std::size_t _starCount;
    std::uint64_t _lastSequence;
    NSUInteger _targetWidth;
    NSUInteger _targetHeight;
    CFTimeInterval _startTime;
    CFTimeInterval _previousFrameTimestamp;
    double _smoothedFrameInterval;
    double _smoothedCpuFrameSeconds;
    double _maxCpuFrameSeconds;
    std::atomic<double> _publishedFramesPerSecond;
    std::atomic<double> _publishedCpuFrameMilliseconds;
    std::atomic<double> _publishedMaxCpuFrameMilliseconds;
    std::atomic<std::uint64_t> _publishedFrameCount;
    std::atomic<std::uint64_t> _completedFrameCount;
    std::atomic<std::uint64_t> _failedFrameCount;
    std::atomic<std::uint64_t> _skippedFrameCount;
    std::atomic<std::uint64_t> _maxGlyphCount;
    std::atomic<std::uint64_t> _maxGlyphBytes;
    std::atomic<double> _gpuFrameMilliseconds;
    std::atomic<bool> _renderFailed;
    id<MTLBuffer> _captureBuffer;
    NSUInteger _captureWidth;
    NSUInteger _captureHeight;
    NSUInteger _captureBytesPerRow;
    BOOL _captureRequested;
    std::atomic<bool> _captureReady;
    BOOL _targetAllocationFailed;
    BOOL _ready;
}

- (instancetype)initWithView:(ThreeBSMetalView*)view
                   snapshots:(threebs::SpscQueue<threebs::RenderSnapshot, 64>*)snapshots
                  noteEvents:(threebs::NoteVisualizationQueue*)noteEvents
                       owner:(threebs::MetalSceneComponent*)owner
      failedBufferAllocation:(int)failedBufferAllocation {
    self = [super init];
    if (self == nil)
        return nil;
    _snapshots = snapshots;
    _noteEvents = noteEvents;
    threebs::NoteVisualizationEvent discardedNote;
    while (_noteEvents->pop(discardedNote)) {}
    _owner = owner;
    _device = [view.device retain];
    _queue = [_device newCommandQueue];
    _presentation = threebs::PresentationState{};
    _hostCamera = _presentation.camera;
    _styles = threebs::makePlanetVisualStyles(_presentation.visual.palette, _presentation.visualSeed);
    _startTime = CACurrentMediaTime();
    _publishedFramesPerSecond.store(0.0, std::memory_order_relaxed);
    _publishedCpuFrameMilliseconds.store(0.0, std::memory_order_relaxed);
    _publishedMaxCpuFrameMilliseconds.store(0.0, std::memory_order_relaxed);
    _publishedFrameCount.store(0, std::memory_order_relaxed);
    _completedFrameCount.store(0, std::memory_order_relaxed);
    _failedFrameCount.store(0, std::memory_order_relaxed);
    _skippedFrameCount.store(0, std::memory_order_relaxed);
    _maxGlyphCount.store(0, std::memory_order_relaxed);
    _maxGlyphBytes.store(0, std::memory_order_relaxed);
    _gpuFrameMilliseconds.store(0.0, std::memory_order_relaxed);
    _renderFailed.store(false, std::memory_order_relaxed);
    _captureReady.store(false, std::memory_order_relaxed);
    _latest.bodies = {{{1.0, {-0.95, 0.2, 0.0}, {}}, {1.0, {0.95, -0.2, 0.0}, {}},
                       {1.0, {0.0, 0.0, 0.0}, {}}}};
    _camera.setState(_presentation.camera, _latest.bodies, 0.0);

    NSError* error = nil;
    NSString* source = [[NSString alloc] initWithBytes:ThreeBSAssets::SceneShaders_metal
                                                length:ThreeBSAssets::SceneShaders_metalSize
                                              encoding:NSUTF8StringEncoding];
    id<MTLLibrary> library = [_device newLibraryWithSource:source options:nil error:&error];
    [source release];
    if (library == nil) {
        NSLog(@"3bs Metal shader error: %@", error);
        threebs::writeMetalDiagnostic("shader", error.localizedDescription);
        return self;
    }

    auto makePipeline = ^id<MTLRenderPipelineState>(NSString* vertexName, NSString* fragmentName,
                                                     MTLPixelFormat format, BOOL depth, BOOL blend) {
        MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
        id<MTLFunction> vertex = [library newFunctionWithName:vertexName];
        id<MTLFunction> fragment = fragmentName != nil ? [library newFunctionWithName:fragmentName] : nil;
        descriptor.vertexFunction = vertex;
        descriptor.fragmentFunction = fragment;
        descriptor.colorAttachments[0].pixelFormat = format;
        if (fragmentName == nil)
            descriptor.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
        descriptor.depthAttachmentPixelFormat = depth ? MTLPixelFormatDepth32Float : MTLPixelFormatInvalid;
        if (blend) {
            descriptor.colorAttachments[0].blendingEnabled = YES;
            descriptor.colorAttachments[0].sourceRGBBlendFactor =
                [vertexName isEqualToString:@"starVertex"] ? MTLBlendFactorOne
                                                           : MTLBlendFactorSourceAlpha;
            descriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        }
        NSError* pipelineError = nil;
        auto pipeline = [_device newRenderPipelineStateWithDescriptor:descriptor error:&pipelineError];
        if (pipeline == nil) {
            NSLog(@"3bs Metal pipeline error (%@/%@): %@", vertexName, fragmentName, pipelineError);
            threebs::writeMetalDiagnostic("pipeline", pipelineError.localizedDescription);
        }
        [vertex release];
        [fragment release];
        [descriptor release];
        return pipeline;
    };

    constexpr auto hdr = MTLPixelFormatRGBA16Float;
    _backgroundPipeline = makePipeline(@"fullscreenVertex", @"backgroundFragment", hdr, YES, NO);
    _starPipeline = makePipeline(@"starVertex", @"starFragment", hdr, YES, YES);
    _trailPipeline = makePipeline(@"trailVertex", @"trailFragment", hdr, YES, YES);
    _planetDepthClearPipeline = makePipeline(@"planetVertex", nil, hdr, YES, NO);
    _planetPipeline = makePipeline(@"planetVertex", @"planetFragment", hdr, YES, NO);
    _cloudPipeline = makePipeline(@"planetVertex", @"cloudFragment", hdr, YES, YES);
    _atmospherePipeline = makePipeline(@"planetVertex", @"atmosphereFragment", hdr, YES, YES);
    _bloomExtractPipeline = makePipeline(@"fullscreenVertex", @"bloomExtractFragment", hdr, NO, NO);
    _blurPipeline = makePipeline(@"fullscreenVertex", @"blurFragment", hdr, NO, NO);
    _compositePipeline = makePipeline(@"fullscreenVertex", @"compositeFragment", view.colorPixelFormat, NO, NO);

    MTLRenderPipelineDescriptor* overlayDescriptor = [MTLRenderPipelineDescriptor new];
    id<MTLFunction> overlayVertex = [library newFunctionWithName:@"overlayVertex"];
    id<MTLFunction> overlayFragment = [library newFunctionWithName:@"overlayFragment"];
    overlayDescriptor.vertexFunction = overlayVertex;
    overlayDescriptor.fragmentFunction = overlayFragment;
    overlayDescriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat;
    overlayDescriptor.colorAttachments[0].blendingEnabled = YES;
    overlayDescriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    overlayDescriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    overlayDescriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    overlayDescriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    NSError* overlayError = nil;
    _overlayPipeline = [_device newRenderPipelineStateWithDescriptor:overlayDescriptor error:&overlayError];
    if (_overlayPipeline == nil)
        threebs::writeMetalDiagnostic("overlay pipeline", overlayError.localizedDescription);
    [overlayVertex release];
    [overlayFragment release];
    [overlayDescriptor release];

    MTLRenderPipelineDescriptor* glyphDescriptor = [MTLRenderPipelineDescriptor new];
    id<MTLFunction> glyphVertex = [library newFunctionWithName:@"glyphVertex"];
    id<MTLFunction> glyphFragment = [library newFunctionWithName:@"glyphFragment"];
    glyphDescriptor.vertexFunction = glyphVertex;
    glyphDescriptor.fragmentFunction = glyphFragment;
    glyphDescriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat;
    glyphDescriptor.colorAttachments[0].blendingEnabled = YES;
    glyphDescriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    glyphDescriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    glyphDescriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    glyphDescriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    NSError* glyphError = nil;
    _glyphPipeline = [_device newRenderPipelineStateWithDescriptor:glyphDescriptor error:&glyphError];
    if (_glyphPipeline == nil)
        threebs::writeMetalDiagnostic("glyph pipeline", glyphError.localizedDescription);
    [glyphVertex release];
    [glyphFragment release];
    [glyphDescriptor release];
    [library release];

    _glyphAtlas = threebs::makeGlyphAtlas(_device);

    // Reversed-Z depth (near = 1, far = 0), so opaque geometry keeps the greater value.
    MTLDepthStencilDescriptor* depth = [MTLDepthStencilDescriptor new];
    depth.depthCompareFunction = MTLCompareFunctionGreater;
    depth.depthWriteEnabled = YES;
    _depthWrite = [_device newDepthStencilStateWithDescriptor:depth];
    depth.depthCompareFunction = MTLCompareFunctionGreaterEqual;
    depth.depthWriteEnabled = NO;
    _depthRead = [_device newDepthStencilStateWithDescriptor:depth];
    depth.depthCompareFunction = MTLCompareFunctionAlways;
    _depthNone = [_device newDepthStencilStateWithDescriptor:depth];
    depth.depthWriteEnabled = YES;
    _depthClear = [_device newDepthStencilStateWithDescriptor:depth];
    [depth release];

    std::vector<std::uint32_t> indices;
    const auto sphere = threebs::makeIcosphere(indices, 4);
    _sphereIndexCount = indices.size();
    int allocationIndex{};
    const auto buffer = [&](std::size_t size, const void* data = nullptr) {
        return threebs::makeSharedBuffer(_device, size, data, failedBufferAllocation, allocationIndex);
    };
    _sphereVertices = buffer(sphere.size() * sizeof(threebs::SphereVertex), sphere.data());
    _sphereIndices = buffer(indices.size() * sizeof(std::uint32_t), indices.data());
    const auto stars = threebs::makeStars();
    _starCount = stars.size();
    _starInstances = buffer(stars.size() * sizeof(threebs::StarInstance), stars.data());
    for (auto& frame : _frames) {
        frame.planets = buffer(sizeof(threebs::PlanetInstance) * threebs::bodyCount);
        frame.clouds = buffer(sizeof(threebs::PlanetInstance) * threebs::bodyCount);
        frame.atmospheres = buffer(sizeof(threebs::PlanetInstance) * threebs::bodyCount);
        frame.trails = buffer(sizeof(_trailStaging));
        frame.overlays = buffer(sizeof(_overlayStaging));
        frame.glyphs = buffer(sizeof(_glyphStaging));
    }

    _ready = _queue != nil && _backgroundPipeline != nil && _starPipeline != nil
        && _trailPipeline != nil && _planetDepthClearPipeline != nil
        && _planetPipeline != nil && _cloudPipeline != nil
        && _atmospherePipeline != nil && _bloomExtractPipeline != nil
        && _blurPipeline != nil && _compositePipeline != nil && _sphereVertices != nil
        && _overlayPipeline != nil && _glyphPipeline != nil && _glyphAtlas != nil
        && _sphereIndices != nil && _starInstances != nil
        && _depthWrite != nil && _depthRead != nil && _depthNone != nil && _depthClear != nil
        && std::all_of(_frames.begin(), _frames.end(), [](const auto& frame) { return frame.ready(); });
    if (!_ready)
        threebs::writeMetalDiagnostic("resources", @"Required renderer resource allocation failed");
    return self;
}

- (void)dealloc {
    [_captureBuffer release];
    [_bloomB release];
    [_bloomA release];
    [_depthTexture release];
    [_sceneTexture release];
    for (auto& frame : _frames)
        frame.release();
    [_starInstances release];
    [_sphereIndices release];
    [_sphereVertices release];
    [_depthClear release];
    [_depthNone release];
    [_depthRead release];
    [_depthWrite release];
    [_glyphAtlas release];
    [_glyphPipeline release];
    [_overlayPipeline release];
    [_compositePipeline release];
    [_blurPipeline release];
    [_bloomExtractPipeline release];
    [_atmospherePipeline release];
    [_cloudPipeline release];
    [_planetPipeline release];
    [_planetDepthClearPipeline release];
    [_trailPipeline release];
    [_starPipeline release];
    [_backgroundPipeline release];
    [_queue release];
    [_device release];
    [super dealloc];
}

- (BOOL)isReady {
    return _ready && !_targetAllocationFailed && !_renderFailed.load(std::memory_order_acquire);
}

- (BOOL)checkEncoder:(id<MTLRenderCommandEncoder>)encoder {
    if (encoder != nil)
        return YES;
    if (!_renderFailed.exchange(true, std::memory_order_acq_rel)) {
        _failedFrameCount.fetch_add(1, std::memory_order_relaxed);
        threebs::writeMetalDiagnostic("encoder", @"Unable to create render command encoder");
    }
    return NO;
}

- (void)setPresentation:(const threebs::PresentationState&)state {
    const auto now = CACurrentMediaTime() - _startTime;
    if (!(state.camera == _hostCamera)) {
        _hostCamera = state.camera;
        _camera.setState(state.camera, _latest.bodies, now);
    }
    if (state.visual.palette != _presentation.visual.palette || state.visualSeed != _presentation.visualSeed)
        _styles = threebs::makePlanetVisualStyles(state.visual.palette, state.visualSeed);
    _presentation = state;
    _presentation.camera = _camera.state();
}

- (threebs::PresentationState)presentation {
    auto state = _presentation;
    state.camera = _camera.state();
    return state;
}

- (void)beginCameraInteraction {
    _camera.beginInteraction(CACurrentMediaTime() - _startTime);
}

- (void)orbitByX:(double)x y:(double)y width:(double)width {
    _camera.orbit(x, y, width, CACurrentMediaTime() - _startTime);
}

- (void)zoomBy:(double)delta {
    _camera.zoom(delta, _latest.bodies, CACurrentMediaTime() - _startTime);
}

- (void)resetViewAtX:(double)x y:(double)y width:(double)width height:(double)height {
    if (_camera.hitTest(x, y, width, height, _latest.bodies) < 0)
        _camera.resetView(_latest.bodies, width / std::max(1.0, height),
                          CACurrentMediaTime() - _startTime);
}

- (void)selectAtX:(double)x y:(double)y width:(double)width height:(double)height {
    const auto selected = _camera.hitTest(x, y, width, height, _latest.bodies);
    _camera.selectFocus(selected, _latest.bodies, CACurrentMediaTime() - _startTime);
}

- (void)finishCameraInteraction {
    _presentation.camera = _camera.state();
    _hostCamera = _presentation.camera;
    if (_owner != nullptr && _owner->onCameraInteractionComplete)
        _owner->onCameraInteractionComplete(_presentation.camera);
}

- (BOOL)notePaneContainsX:(double)x y:(double)y width:(double)width height:(double)height {
    const auto layout = threebs::computeNotePaneLayout(_presentation.notePaneStyle,
        _presentation.notePaneMinimized, width, height, 1.0);
    return x >= layout.left && x <= layout.left + layout.width
        && y >= layout.top && y <= layout.top + layout.height;
}

- (void)notePaneClickAtX:(double)x y:(double)y width:(double)width height:(double)height {
    const auto layout = threebs::computeNotePaneLayout(_presentation.notePaneStyle,
        _presentation.notePaneMinimized, width, height, 1.0);
    if (_presentation.notePaneMinimized) {
        _presentation.notePaneMinimized = NO;
        if (_owner != nullptr && _owner->onNotePaneMinimizedChanged)
            _owner->onNotePaneMinimizedChanged(_presentation.notePaneMinimized);
        return;
    }
    const auto inButton = [](double px, double py, double bx, double by, double size) {
        return px >= bx && px <= bx + size && py >= by && py <= by + size;
    };
    if (inButton(x, y, layout.minimizeX, layout.minimizeY, layout.buttonSize)) {
        _presentation.notePaneMinimized = YES;
        if (_owner != nullptr && _owner->onNotePaneMinimizedChanged)
            _owner->onNotePaneMinimizedChanged(_presentation.notePaneMinimized);
        return;
    }
    if (inButton(x, y, layout.styleX, layout.styleY, layout.buttonSize)) {
        _presentation.notePaneStyle = _presentation.notePaneStyle == threebs::NotePaneStyle::Horizontal
            ? threebs::NotePaneStyle::Vertical : threebs::NotePaneStyle::Horizontal;
        if (_owner != nullptr && _owner->onNotePaneStyleChanged)
            _owner->onNotePaneStyleChanged(_presentation.notePaneStyle);
        return;
    }
}

- (void)mtkView:(MTKView*)view drawableSizeWillChange:(CGSize)size {
    (void)view;
    (void)size;
    _targetWidth = 0;
    _targetHeight = 0;
}

- (BOOL)ensureTargetsForView:(MTKView*)view {
    const auto width = std::max<NSUInteger>(1U, static_cast<NSUInteger>(view.drawableSize.width));
    const auto height = std::max<NSUInteger>(1U, static_cast<NSUInteger>(view.drawableSize.height));
    if (_targetWidth == width && _targetHeight == height && _sceneTexture != nil
        && _depthTexture != nil && _bloomA != nil && _bloomB != nil)
        return YES;
    MTLTextureDescriptor* scene = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                    width:width height:height mipmapped:NO];
    scene.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    scene.storageMode = MTLStorageModePrivate;
    auto sceneTexture = [_device newTextureWithDescriptor:scene];
    MTLTextureDescriptor* depth = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                    width:width height:height mipmapped:NO];
    depth.usage = MTLTextureUsageRenderTarget;
    depth.storageMode = MTLStorageModePrivate;
    auto depthTexture = [_device newTextureWithDescriptor:depth];
    const auto bloomWidth = std::max<NSUInteger>(1U, width / 2U);
    const auto bloomHeight = std::max<NSUInteger>(1U, height / 2U);
    MTLTextureDescriptor* bloom = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                    width:bloomWidth height:bloomHeight mipmapped:NO];
    bloom.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    bloom.storageMode = MTLStorageModePrivate;
    auto bloomA = [_device newTextureWithDescriptor:bloom];
    auto bloomB = [_device newTextureWithDescriptor:bloom];
    if (sceneTexture == nil || depthTexture == nil || bloomA == nil || bloomB == nil) {
        [sceneTexture release];
        [depthTexture release];
        [bloomA release];
        [bloomB release];
        if (!_targetAllocationFailed) {
            _failedFrameCount.fetch_add(1, std::memory_order_relaxed);
            threebs::writeMetalDiagnostic("targets", @"Render target allocation failed; MIDI remains available");
        }
        _targetAllocationFailed = YES;
        return NO;
    }
    // Install an entire valid target set at once. Command buffers retain earlier
    // sets until completion, so a resize cannot invalidate in-flight textures.
    [_sceneTexture release];
    [_depthTexture release];
    [_bloomA release];
    [_bloomB release];
    _sceneTexture = sceneTexture;
    _depthTexture = depthTexture;
    _bloomA = bloomA;
    _bloomB = bloomB;
    _targetWidth = width;
    _targetHeight = height;
    _targetAllocationFailed = NO;
    return YES;
}

- (void)drawInMTKView:(MTKView*)view {
    if (!_ready || _renderFailed.load(std::memory_order_acquire))
        return;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (drawable == nil)
        return;
    const auto frameStarted = CACurrentMediaTime();
    if (_previousFrameTimestamp > 0.0) {
        const auto interval = frameStarted - _previousFrameTimestamp;
        _smoothedFrameInterval = _smoothedFrameInterval <= 0.0
            ? interval : 0.9 * _smoothedFrameInterval + 0.1 * interval;
        if (_smoothedFrameInterval > 0.0)
            _publishedFramesPerSecond.store(1.0 / _smoothedFrameInterval,
                                            std::memory_order_relaxed);
    }
    _previousFrameTimestamp = frameStarted;
    if (![self ensureTargetsForView:view])
        return;

    const auto now = CACurrentMediaTime() - _startTime;
    threebs::RenderSnapshot incoming;
    BOOL received = NO;
    for (std::size_t drained = 0; drained < 64U && _snapshots->pop(incoming); ++drained) {
        _latest = incoming;
        received = YES;
    }
    threebs::NoteVisualizationEvent noteEvent;
    for (std::size_t drained = 0; drained < 2048U && _noteEvents->pop(noteEvent); ++drained)
        (void)_noteHistory.append(noteEvent);
    _noteHistory.advance(_latest, now);
    const auto retainedTrailSeconds = std::clamp(static_cast<double>(_presentation.visual.trailSeconds), 5.0, 60.0);
    if (received && _latest.sequence != _lastSequence) {
        _lastSequence = _latest.sequence;
        for (std::size_t body = 0; body < threebs::bodyCount; ++body)
            _trails[body].append(_latest.bodies[body].position, now, _latest.trajectoryRevision,
                                  retainedTrailSeconds);
    }
    for (auto& trail : _trails)
        trail.prune(now, retainedTrailSeconds);

    _camera.update(now, _latest.bodies,
                   static_cast<double>(_targetWidth) / static_cast<double>(_targetHeight));
    const auto basis = _camera.basis();
    threebs::SceneUniforms uniforms;
    uniforms.cameraPosition = threebs::vector(basis.position, 1.0F);
    uniforms.cameraRight = threebs::vector(basis.right);
    uniforms.cameraUp = threebs::vector(basis.up);
    uniforms.cameraForward = threebs::vector(basis.forward);
    uniforms.viewportTime = {static_cast<float>(_targetWidth), static_cast<float>(_targetHeight),
                             static_cast<float>(now), 0.0F};
    uniforms.renderSettings = {_presentation.visual.bloom, _presentation.visual.starDensity,
                               _presentation.visual.extrusion, _presentation.visual.trailWidth};

    auto lease = _frameOwnership.tryAcquire();
    if (!lease) {
        _skippedFrameCount.fetch_add(1, std::memory_order_relaxed);
        return;
    }
    auto& frame = _frames[lease.index()];
    auto* planets = static_cast<threebs::PlanetInstance*>(frame.planets.contents);
    auto* clouds = static_cast<threebs::PlanetInstance*>(frame.clouds.contents);
    auto* atmospheres = static_cast<threebs::PlanetInstance*>(frame.atmospheres.contents);
    for (std::size_t body = 0; body < threebs::bodyCount; ++body) {
        const auto& source = _latest.bodies[body];
        const auto& style = _styles[body];
        threebs::PlanetInstance instance;
        instance.centerRadius = threebs::vector(source.position,
            static_cast<float>(threebs::planetRadius(source.mass)));
        instance.colour0 = threebs::colour(style.colours[0]);
        instance.colour1 = threebs::colour(style.colours[1]);
        instance.colour2 = threebs::colour(style.colours[2]);
        instance.colour3 = threebs::colour(style.colours[3]);
        instance.style0 = {static_cast<float>(style.seed), style.terrainScale, style.oceanLevel, 0.0F};
        instance.style1 = {style.rotationRate, style.cloudRate, style.axialTilt, 0.0F};
        planets[body] = instance;
        clouds[body] = instance;
        clouds[body].centerRadius.w *= 1.025F;
        atmospheres[body] = instance;
        atmospheres[body].centerRadius.w *= 1.085F;
    }

    std::array<NSRange, threebs::bodyCount> trailRanges{};
    std::size_t trailVertexCount{};
    const auto trailSeconds = retainedTrailSeconds;
    for (std::size_t body = 0; body < threebs::bodyCount; ++body) {
        const auto sampleCount = _trails[body].tessellate(_trailSamples);
        trailRanges[body].location = trailVertexCount;
        for (std::size_t index = 0; index < sampleCount; ++index) {
            const auto previous = _trailSamples[index == 0U ? index : index - 1U].position;
            const auto current = _trailSamples[index].position;
            const auto next = _trailSamples[index + 1U < sampleCount ? index + 1U : index].position;
            const auto age = static_cast<float>(std::clamp((_trailSamples[index].time - (now - trailSeconds))
                                                           / trailSeconds, 0.0, 1.0));
            const auto trailColour = _styles[body].colours[2];
            for (const auto side : {-1.0F, 1.0F}) {
                auto& vertex = _trailStaging[trailVertexCount++];
                vertex.previousSide = threebs::vector(previous, side);
                vertex.currentAge = threebs::vector(current, age);
                // Preserve the established thin-ribbon brightness cap.
                vertex.nextWidth = threebs::vector(next, std::min(_presentation.visual.trailWidth, 0.95F));
                vertex.colour = threebs::colour(trailColour, 0.72F);
            }
        }
        trailRanges[body].length = trailVertexCount - trailRanges[body].location;
    }
    if (trailVertexCount > 0U)
        std::memcpy(frame.trails.contents, _trailStaging.data(),
                    trailVertexCount * sizeof(threebs::TrailVertex));

    std::size_t overlayCount{};
    const auto appendOverlay = [&](float x, float y, float width, float height,
                                   simd_float4 overlayColour) {
        if (overlayCount >= threebs::overlayInstanceCapacity)
            return;
        _overlayStaging[overlayCount++] = {{x, y, width, height}, overlayColour};
    };
    std::size_t glyphCount{};
    const auto appendGlyph = [&](float x, float y, float width, float height,
                                 simd_float4 uvRect, simd_float4 tint) {
        if (glyphCount >= threebs::glyphInstanceCapacity)
            return;
        _glyphStaging[glyphCount++] = {{x, y, width, height}, uvRect, tint};
    };
    const auto backingScale = static_cast<float>(std::max<CGFloat>(1.0, view.window.backingScaleFactor));
    const auto appendText = [&](float x, float y, float charHeight, simd_float4 tint,
                                const char* text) {
        const auto charWidth = charHeight * static_cast<float>(threebs::glyphCellWidth)
                               / static_cast<float>(threebs::glyphCellHeight);
        const auto du = 1.0F / static_cast<float>(threebs::glyphAtlasColumns);
        const auto dv = 1.0F / static_cast<float>(threebs::glyphAtlasRows);
        float cursor = x;
        for (const char* character = text; *character != '\0'; ++character) {
            int code = static_cast<unsigned char>(*character);
            if (code < 32 || code > 126)
                code = 32;
            const auto glyph = code - 32;
            const auto column = glyph % static_cast<int>(threebs::glyphAtlasColumns);
            const auto row = glyph / static_cast<int>(threebs::glyphAtlasColumns);
            appendGlyph(cursor, y, charWidth, charHeight,
                        simd_make_float4(static_cast<float>(column) * du,
                                         static_cast<float>(row) * dv, du, dv),
                        tint);
            cursor += charWidth;
        }
    };
    const auto bodyTint = [&](std::size_t body, float alpha) {
        const auto bodyColour = _styles[body].colours[2];
        const auto lift = body == 2U ? 0.30F : 0.0F;
        return simd_make_float4(bodyColour.r + (1.0F - bodyColour.r) * lift,
                                bodyColour.g + (1.0F - bodyColour.g) * lift,
                                bodyColour.b + (1.0F - bodyColour.b) * lift, alpha);
    };
    const auto layout = threebs::computeNotePaneLayout(_presentation.notePaneStyle,
        _presentation.notePaneMinimized, static_cast<double>(_targetWidth),
        static_cast<double>(_targetHeight), backingScale);
    const auto s = backingScale;
    const auto left = static_cast<float>(layout.left);
    const auto top = static_cast<float>(layout.top);
    const auto paneWidth = static_cast<float>(layout.width);
    const auto paneHeight = static_cast<float>(layout.height);
    const auto noteEndTime = [&](const threebs::NoteHistoryEntry& entry) {
        return entry.active ? now
            : std::max(entry.endTime, entry.startTime + threebs::minimumNoteDisplaySeconds);
    };
    if (_presentation.notePaneMinimized) {
        appendOverlay(left, top, paneWidth, paneHeight,
                      simd_make_float4(0.025F, 0.035F, 0.065F, 0.84F));
        for (std::size_t body = 0; body < threebs::bodyCount; ++body)
            appendOverlay(left + 9.0F * s, top + (10.0F + static_cast<float>(body) * 10.0F) * s,
                          24.0F * s, 3.0F * s, bodyTint(body, 0.9F));
    } else {
        appendOverlay(left, top, paneWidth, paneHeight,
                      simd_make_float4(0.018F, 0.026F, 0.052F, 0.82F));
        // Shared minimize and style-toggle buttons.
        appendOverlay(static_cast<float>(layout.minimizeX), static_cast<float>(layout.minimizeY),
                      static_cast<float>(layout.buttonSize), static_cast<float>(layout.buttonSize),
                      simd_make_float4(0.18F, 0.23F, 0.34F, 0.72F));
        appendOverlay(static_cast<float>(layout.minimizeX) + 5.0F * s,
                      static_cast<float>(layout.minimizeY) + 10.5F * s, 13.0F * s, 1.5F * s,
                      simd_make_float4(0.72F, 0.81F, 0.88F, 0.92F));
        appendOverlay(static_cast<float>(layout.styleX), static_cast<float>(layout.styleY),
                      static_cast<float>(layout.buttonSize), static_cast<float>(layout.buttonSize),
                      simd_make_float4(0.18F, 0.23F, 0.34F, 0.72F));
        const auto iconColour = simd_make_float4(0.80F, 0.87F, 0.95F, 0.95F);
        for (int line = 0; line < 3; ++line) {
            if (_presentation.notePaneStyle == threebs::NotePaneStyle::Horizontal)
                appendOverlay(static_cast<float>(layout.styleX) + 5.0F * s,
                              static_cast<float>(layout.styleY) + (6.0F + line * 5.0F) * s,
                              14.0F * s, 1.0F * s, iconColour);
            else
                appendOverlay(static_cast<float>(layout.styleX) + (6.0F + line * 5.0F) * s,
                              static_cast<float>(layout.styleY) + 5.0F * s,
                              1.0F * s, 14.0F * s, iconColour);
        }

        if (_presentation.notePaneStyle == threebs::NotePaneStyle::Vertical) {
            const auto headerHeight = 26.0F * s;
            const auto contentTop = top + headerHeight + 6.0F * s;
            const auto contentBottom = top + paneHeight - 6.0F * s;
            const auto contentHeight = contentBottom - contentTop;
            const auto gutter = 8.0F * s;
            const auto columnWidth = (paneWidth - 2.0F * gutter) / static_cast<float>(threebs::bodyCount);
            constexpr int rowCount = 16;
            for (int row = 0; row <= rowCount; ++row) {
                const auto gridY = contentTop + static_cast<float>(row) / rowCount * contentHeight;
                const auto alpha = row % 4 == 0 ? 0.20F : 0.08F;
                appendOverlay(left + gutter, gridY, paneWidth - 2.0F * gutter, 1.0F * s,
                              simd_make_float4(0.40F, 0.50F, 0.66F, alpha));
            }
            appendOverlay(left + gutter, contentTop, paneWidth - 2.0F * gutter, 2.0F * s,
                          simd_make_float4(0.92F, 0.96F, 1.0F, 0.55F));
            for (std::size_t body = 0; body < threebs::bodyCount; ++body) {
                const auto columnLeft = left + gutter + static_cast<float>(body) * columnWidth;
                if (body > 0U)
                    appendOverlay(columnLeft - 0.5F * s, contentTop, 1.0F * s, contentHeight,
                                  simd_make_float4(0.30F, 0.37F, 0.48F, 0.25F));
                for (const auto& entry : _noteHistory.history()[body]) {
                    if (!entry.valid || noteEndTime(entry) < now - threebs::noteHistorySeconds)
                        continue;
                    const auto age = std::max(0.0, now - entry.startTime);
                    const auto ageAmount = static_cast<float>(age / threebs::noteHistorySeconds);
                    if (ageAmount > 1.0F)
                        continue;
                    const auto noteY = contentTop + ageAmount * contentHeight;
                    if (noteY > contentBottom)
                        continue;
                    const auto fade = 1.0F - ageAmount;
                    const auto velocity = static_cast<float>(entry.velocity) / 127.0F;
                    const auto rowHeight = 14.0F * s;
                    if (entry.active)
                        appendOverlay(columnLeft + 1.0F * s, noteY - rowHeight * 0.5F,
                                      columnWidth - 2.0F * s, rowHeight,
                                      bodyTint(body, 0.16F * (0.5F + 0.5F * fade)));
                    char name[4];
                    threebs::formatNoteName(entry.note, name);
                    appendText(columnLeft + 4.0F * s, noteY - 6.5F * s, 13.0F * s,
                               bodyTint(body, std::clamp(0.45F + 0.55F * fade, 0.0F, 1.0F)), name);
                    const auto tickHeight = 11.0F * s * velocity;
                    appendOverlay(columnLeft + columnWidth - 5.0F * s, noteY - tickHeight * 0.5F,
                                  3.0F * s, tickHeight, bodyTint(body, std::clamp(0.2F + 0.5F * fade, 0.0F, 1.0F)));
                }
            }
        } else {
            const auto contentLeft = left + 24.0F * s;
            const auto contentRight = left + paneWidth - 10.0F * s;
            const auto contentTop = top + 34.0F * s;
            const auto laneHeight = (paneHeight - 42.0F * s) / static_cast<float>(threebs::bodyCount);
            for (std::size_t body = 0; body < threebs::bodyCount; ++body) {
                const auto laneTop = contentTop + static_cast<float>(body) * laneHeight;
                appendOverlay(left + 10.0F * s, laneTop + laneHeight * 0.5F - 3.0F * s,
                              7.0F * s, 7.0F * s, bodyTint(body, 0.95F));
                if (body > 0U)
                    appendOverlay(contentLeft, laneTop, contentRight - contentLeft, 1.0F * s,
                                  simd_make_float4(0.30F, 0.37F, 0.48F, 0.32F));
                for (const auto& entry : _noteHistory.history()[body]) {
                    if (!entry.valid)
                        continue;
                    const auto endTime = noteEndTime(entry);
                    if (endTime < now - threebs::noteHistorySeconds)
                        continue;
                    const auto width = contentRight - contentLeft;
                    const auto startAmount = static_cast<float>(
                        (entry.startTime - (now - threebs::noteHistorySeconds)) / threebs::noteHistorySeconds);
                    const auto endAmount = static_cast<float>(
                        (endTime - (now - threebs::noteHistorySeconds)) / threebs::noteHistorySeconds);
                    const auto x0 = std::clamp(contentLeft + startAmount * width, contentLeft, contentRight);
                    const auto x1 = std::clamp(contentLeft + endAmount * width, contentLeft, contentRight);
                    const auto velocity = static_cast<float>(entry.velocity) / 127.0F;
                    const auto barHeight = (4.0F + velocity * 4.0F) * s;
                    const auto pitch = static_cast<float>(entry.note) / 127.0F;
                    const auto noteY = laneTop + (laneHeight - barHeight - 3.0F * s) * (1.0F - pitch)
                                       + 1.5F * s;
                    appendOverlay(x0, noteY, std::max(2.0F * s, x1 - x0), barHeight,
                                  bodyTint(body, 0.38F + velocity * 0.58F));
                }
            }
        }
    }

    const auto overlayBytes = overlayCount * sizeof(threebs::OverlayInstance);
    const auto glyphBytes = glyphCount * sizeof(threebs::GlyphInstance);
    if (overlayBytes > 0U)
        std::memcpy(frame.overlays.contents, _overlayStaging.data(), overlayBytes);
    if (glyphBytes > 0U)
        std::memcpy(frame.glyphs.contents, _glyphStaging.data(), glyphBytes);
    _maxGlyphCount.store(std::max(_maxGlyphCount.load(std::memory_order_relaxed),
                                  static_cast<std::uint64_t>(glyphCount)), std::memory_order_relaxed);
    _maxGlyphBytes.store(std::max(_maxGlyphBytes.load(std::memory_order_relaxed),
                                  static_cast<std::uint64_t>(glyphBytes)), std::memory_order_relaxed);

    id<MTLCommandBuffer> command = [_queue commandBuffer];
    if (command == nil) {
        _renderFailed.store(true, std::memory_order_release);
        _failedFrameCount.fetch_add(1, std::memory_order_relaxed);
        threebs::writeMetalDiagnostic("command", @"Unable to create Metal command buffer");
        return;
    }
    command.label = @"3bs scene, bloom and note history";
    MTLRenderPassDescriptor* scenePass = [MTLRenderPassDescriptor renderPassDescriptor];
    scenePass.colorAttachments[0].texture = _sceneTexture;
    scenePass.colorAttachments[0].loadAction = MTLLoadActionClear;
    scenePass.colorAttachments[0].storeAction = MTLStoreActionStore;
    scenePass.colorAttachments[0].clearColor = MTLClearColorMake(0.0005, 0.001, 0.004, 1.0);
    scenePass.depthAttachment.texture = _depthTexture;
    scenePass.depthAttachment.loadAction = MTLLoadActionClear;
    scenePass.depthAttachment.storeAction = MTLStoreActionStore;
    scenePass.depthAttachment.clearDepth = 0.0;
    id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:scenePass];
    if (![self checkEncoder:encoder])
        return;
    [encoder setCullMode:MTLCullModeNone];
    [encoder setDepthStencilState:_depthNone];
    [encoder setRenderPipelineState:_backgroundPipeline];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

    // Draw the sky before opaque geometry. This keeps stars additive and lets planets occlude them.
    [encoder setDepthStencilState:_depthNone];
    [encoder setRenderPipelineState:_starPipeline];
    [encoder setVertexBuffer:_starInstances offset:0 atIndex:0];
    [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6
              instanceCount:_starCount];

    [encoder setDepthStencilState:_depthRead];
    [encoder setRenderPipelineState:_trailPipeline];
    [encoder setVertexBuffer:frame.trails offset:0 atIndex:0];
    [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1];
    for (const auto range : trailRanges) {
        if (range.length >= 4U)
            [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:range.location vertexCount:range.length];
    }

    const auto order = threebs::CameraController::planetOcclusionOrder(basis.position, _latest.bodies);
    const MTLViewport viewport{0.0, 0.0, static_cast<double>(_targetWidth),
                               static_cast<double>(_targetHeight), 0.0, 1.0};
    auto depthClearViewport = viewport;
    depthClearViewport.zfar = 0.0;
    [encoder setVertexBuffer:_sphereVertices offset:0 atIndex:0];
    [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:2];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];

    const auto drawSphere = [&](id<MTLRenderPipelineState> pipeline, id<MTLBuffer> instances,
                                std::size_t body) {
        [encoder setRenderPipelineState:pipeline];
        [encoder setVertexBuffer:instances offset:0 atIndex:1];
        [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_sphereIndexCount
                             indexType:MTLIndexTypeUInt32 indexBuffer:_sphereIndices indexBufferOffset:0
                         instanceCount:1 baseVertex:0 baseInstance:body];
    };
    for (auto layer = order.rbegin(); layer != order.rend(); ++layer) {
        if (layer != order.rbegin()) {
            // Preserve the composited colour and clear depth within this planet's
            // outer silhouette. Its own surface still depth-tests its atmosphere.
            [encoder setCullMode:MTLCullModeNone];
            [encoder setDepthStencilState:_depthClear];
            [encoder setViewport:depthClearViewport];
            drawSphere(_planetDepthClearPipeline, frame.atmospheres, *layer);
            [encoder setViewport:viewport];
        }
        [encoder setCullMode:MTLCullModeBack];
        [encoder setDepthStencilState:_depthWrite];
        drawSphere(_planetPipeline, frame.planets, *layer);
        [encoder setDepthStencilState:_depthRead];
        drawSphere(_cloudPipeline, frame.clouds, *layer);
        [encoder setCullMode:MTLCullModeFront];
        drawSphere(_atmospherePipeline, frame.atmospheres, *layer);
    }
    [encoder endEncoding];

    MTLRenderPassDescriptor* bloomPass = [MTLRenderPassDescriptor renderPassDescriptor];
    bloomPass.colorAttachments[0].texture = _bloomA;
    bloomPass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    bloomPass.colorAttachments[0].storeAction = MTLStoreActionStore;
    encoder = [command renderCommandEncoderWithDescriptor:bloomPass];
    if (![self checkEncoder:encoder])
        return;
    [encoder setRenderPipelineState:_bloomExtractPipeline];
    [encoder setFragmentTexture:_sceneTexture atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];

    threebs::PostUniforms post;
    post.texel = {1.0F / static_cast<float>(_bloomA.width), 1.0F / static_cast<float>(_bloomA.height)};
    post.direction = {1.0F, 0.0F};
    post.bloom = _presentation.visual.bloom;
    MTLRenderPassDescriptor* blurPass = [MTLRenderPassDescriptor renderPassDescriptor];
    blurPass.colorAttachments[0].texture = _bloomB;
    blurPass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    blurPass.colorAttachments[0].storeAction = MTLStoreActionStore;
    encoder = [command renderCommandEncoderWithDescriptor:blurPass];
    if (![self checkEncoder:encoder])
        return;
    [encoder setRenderPipelineState:_blurPipeline];
    [encoder setFragmentTexture:_bloomA atIndex:0];
    [encoder setFragmentBytes:&post length:sizeof(post) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    blurPass.colorAttachments[0].texture = _bloomA;
    encoder = [command renderCommandEncoderWithDescriptor:blurPass];
    if (![self checkEncoder:encoder])
        return;
    post.direction = {0.0F, 1.0F};
    [encoder setRenderPipelineState:_blurPipeline];
    [encoder setFragmentTexture:_bloomB atIndex:0];
    [encoder setFragmentBytes:&post length:sizeof(post) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];

    MTLRenderPassDescriptor* compositePass = view.currentRenderPassDescriptor;
    if (compositePass == nil)
        return;
    compositePass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    encoder = [command renderCommandEncoderWithDescriptor:compositePass];
    if (![self checkEncoder:encoder])
        return;
    [encoder setRenderPipelineState:_compositePipeline];
    [encoder setFragmentTexture:_sceneTexture atIndex:0];
    [encoder setFragmentTexture:_bloomA atIndex:1];
    [encoder setFragmentBytes:&post length:sizeof(post) atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    if (overlayCount > 0U) {
        [encoder setRenderPipelineState:_overlayPipeline];
        [encoder setVertexBuffer:frame.overlays offset:0 atIndex:0];
        [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6
                  instanceCount:overlayCount];
    }
    if (glyphCount > 0U) {
        [encoder setRenderPipelineState:_glyphPipeline];
        [encoder setVertexBuffer:frame.glyphs offset:0 atIndex:0];
        [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:1];
        [encoder setFragmentTexture:_glyphAtlas atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6
                  instanceCount:glyphCount];
    }
    [encoder endEncoding];
    BOOL capturesFrame = NO;
    if (_captureRequested) {
        _captureRequested = NO;
        _captureWidth = drawable.texture.width;
        _captureHeight = drawable.texture.height;
        _captureBytesPerRow = (_captureWidth * 4U + 255U) & ~NSUInteger(255U);
        [_captureBuffer release];
        _captureBuffer = [_device newBufferWithLength:_captureBytesPerRow * _captureHeight
                                             options:MTLResourceStorageModeShared];
        if (_captureBuffer == nil) {
            threebs::writeMetalDiagnostic("capture", @"Frame capture allocation failed");
        } else {
            id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
            if (blit == nil) {
                _renderFailed.store(true, std::memory_order_release);
                _failedFrameCount.fetch_add(1, std::memory_order_relaxed);
                threebs::writeMetalDiagnostic("capture", @"Frame capture encoder unavailable");
                return;
            }
            [blit copyFromTexture:drawable.texture sourceSlice:0 sourceLevel:0
                    sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(_captureWidth, _captureHeight, 1)
                        toBuffer:_captureBuffer destinationOffset:0
          destinationBytesPerRow:_captureBytesPerRow
        destinationBytesPerImage:_captureBytesPerRow * _captureHeight];
            [blit endEncoding];
            capturesFrame = YES;
        }
    }
    [command presentDrawable:drawable];
    const auto completedSlot = lease.handOff();
    // Capturing self keeps its buffers/pool alive if an editor closes while the
    // GPU is finishing. This callback never touches the component owner or MIDI.
    [command addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status == MTLCommandBufferStatusCompleted) {
            const auto gpuSeconds = completed.GPUEndTime - completed.GPUStartTime;
            if (std::isfinite(gpuSeconds) && gpuSeconds >= 0.0)
                _gpuFrameMilliseconds.store(gpuSeconds * 1000.0, std::memory_order_relaxed);
            if (capturesFrame)
                _captureReady.store(true, std::memory_order_release);
            _completedFrameCount.fetch_add(1, std::memory_order_release);
        } else {
            _failedFrameCount.fetch_add(1, std::memory_order_release);
            if (!_renderFailed.exchange(true, std::memory_order_acq_rel))
                threebs::writeMetalDiagnostic("GPU command", completed.error.localizedDescription);
        }
        (void)_frameOwnership.complete(completedSlot);
    }];
    [command commit];

    const auto cpuFrameSeconds = CACurrentMediaTime() - frameStarted;
    _smoothedCpuFrameSeconds = _smoothedCpuFrameSeconds <= 0.0
        ? cpuFrameSeconds : 0.9 * _smoothedCpuFrameSeconds + 0.1 * cpuFrameSeconds;
    _maxCpuFrameSeconds = std::max(_maxCpuFrameSeconds, cpuFrameSeconds);
    _publishedCpuFrameMilliseconds.store(_smoothedCpuFrameSeconds * 1000.0,
                                         std::memory_order_relaxed);
    _publishedMaxCpuFrameMilliseconds.store(_maxCpuFrameSeconds * 1000.0,
                                            std::memory_order_relaxed);
    _publishedFrameCount.fetch_add(1, std::memory_order_relaxed);
}

- (void)requestFrameCapture {
    if (_captureRequested || (_captureBuffer != nil && !_captureReady.load(std::memory_order_acquire)))
        return;
    _captureReady.store(false, std::memory_order_release);
    _captureRequested = YES;
}

- (threebs::RendererFrameCapture)frameCapture {
    threebs::RendererFrameCapture result;
    if (!_captureReady.load(std::memory_order_acquire) || _captureBuffer == nil)
        return result;
    result.width = _captureWidth;
    result.height = _captureHeight;
    result.bgraPixels.resize(result.width * result.height * 4U);
    const auto* source = static_cast<const std::uint8_t*>(_captureBuffer.contents);
    for (std::size_t row = 0; row < result.height; ++row)
        std::memcpy(result.bgraPixels.data() + row * result.width * 4U,
                    source + row * _captureBytesPerRow, result.width * 4U);
    return result;
}

- (threebs::RendererPerformanceMetrics)performanceMetrics {
    return {
        _publishedFramesPerSecond.load(std::memory_order_relaxed),
        _publishedCpuFrameMilliseconds.load(std::memory_order_relaxed),
        _publishedMaxCpuFrameMilliseconds.load(std::memory_order_relaxed),
        _publishedFrameCount.load(std::memory_order_relaxed),
        _completedFrameCount.load(std::memory_order_acquire),
        _failedFrameCount.load(std::memory_order_acquire),
        _skippedFrameCount.load(std::memory_order_relaxed),
        _maxGlyphCount.load(std::memory_order_relaxed),
        _maxGlyphBytes.load(std::memory_order_relaxed),
        _gpuFrameMilliseconds.load(std::memory_order_relaxed)
    };
}
@end

namespace threebs {

class MetalSceneComponent::Impl {
public:
    Impl(MetalSceneComponent& owner, SpscQueue<RenderSnapshot, 64>& snapshots,
         NoteVisualizationQueue& noteVisualizationEvents, int failedBufferAllocation) {
        auto device = MTLCreateSystemDefaultDevice();
        if (device == nil) {
            std::fprintf(stderr, "3bs Metal device unavailable\n");
            return;
        }
        view = [[ThreeBSMetalView alloc] initWithFrame:NSMakeRect(0, 0, 800, 500) device:device];
        [device release];
        if (view == nil)
            return;
        view.colorPixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
        view.clearColor = MTLClearColorMake(0.001, 0.002, 0.008, 1.0);
        view.preferredFramesPerSecond = 60;
        view.paused = NO;
        view.enableSetNeedsDisplay = NO;
        delegate = [[ThreeBSMetalDelegate alloc] initWithView:view snapshots:&snapshots
                                                  noteEvents:&noteVisualizationEvents owner:&owner
                                       failedBufferAllocation:failedBufferAllocation];
        view.sceneDelegate = delegate;
        view.delegate = delegate;
        owner.setView(static_cast<void*>(view));
    }

    ~Impl() {
        view.delegate = nil;
        view.sceneDelegate = nil;
        [delegate release];
        [view release];
    }

    ThreeBSMetalView* view{};
    ThreeBSMetalDelegate* delegate{};
};

MetalSceneComponent::MetalSceneComponent(SpscQueue<RenderSnapshot, 64>& snapshots,
                                         NoteVisualizationQueue& noteVisualizationEvents)
    : MetalSceneComponent(snapshots, noteVisualizationEvents, -1) {}

MetalSceneComponent::MetalSceneComponent(SpscQueue<RenderSnapshot, 64>& snapshots,
                                         NoteVisualizationQueue& noteVisualizationEvents,
                                         int failedBufferAllocation)
    : impl_(std::make_unique<Impl>(*this, snapshots, noteVisualizationEvents,
                                  failedBufferAllocation)) {}

MetalSceneComponent::~MetalSceneComponent() {
    setView(nullptr);
}

void MetalSceneComponent::setPresentationState(const PresentationState& state) noexcept {
    if (impl_ != nullptr && impl_->delegate != nil)
        [impl_->delegate setPresentation:state];
}

PresentationState MetalSceneComponent::presentationState() const noexcept {
    if (impl_ != nullptr && impl_->delegate != nil)
        return [impl_->delegate presentation];
    return {};
}

bool MetalSceneComponent::rendererAvailable() const noexcept {
    return impl_ != nullptr && impl_->delegate != nil && [impl_->delegate isReady];
}

RendererPerformanceMetrics MetalSceneComponent::performanceMetrics() const noexcept {
    if (impl_ != nullptr && impl_->delegate != nil)
        return [impl_->delegate performanceMetrics];
    return {};
}

void MetalSceneComponent::requestFrameCapture() {
    if (impl_ != nullptr && impl_->delegate != nil) {
        impl_->view.framebufferOnly = NO;
        [impl_->delegate requestFrameCapture];
    }
}

RendererFrameCapture MetalSceneComponent::frameCapture() const {
    if (impl_ != nullptr && impl_->delegate != nil)
        return [impl_->delegate frameCapture];
    return {};
}

} // namespace threebs
