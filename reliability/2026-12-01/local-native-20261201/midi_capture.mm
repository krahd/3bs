// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 Tomas Laurenzo

#import <CoreMIDI/CoreMIDI.h>
#import <CoreFoundation/CoreFoundation.h>
#import <mach/mach_time.h>
#include <cstdio>
#include <cstring>
#include <unistd.h>

static void receive(const MIDIPacketList* packets, void* context, void*) {
    auto* out = static_cast<FILE*>(context);
    auto* packet = &packets->packet[0];
    for (UInt32 i = 0; i < packets->numPackets; ++i) {
        std::fprintf(out, "%llu\t%llu\t", mach_absolute_time(), packet->timeStamp);
        for (UInt16 j = 0; j < packet->length; ++j) std::fprintf(out, "%02x", packet->data[j]);
        std::fputc('\n', out);
        packet = MIDIPacketNext(packet);
    }
    std::fflush(out);
}

int main(int argc, char** argv) {
    if (argc != 2) return 2;
    FILE* out = std::fopen(argv[1], "w");
    if (!out) { std::perror("capture file"); return 1; }
    MIDIClientRef client{};
    MIDIPortRef port{};
    OSStatus status = MIDIClientCreate(CFSTR("3bs qualification receiver"), nullptr, nullptr, &client);
    if (status != noErr) { std::fprintf(stderr, "MIDIClientCreate: %d\n", status); return 1; }
    status = MIDIInputPortCreate(client, CFSTR("3bs qualification input"), receive, out, &port);
    if (status != noErr) { std::fprintf(stderr, "MIDIInputPortCreate: %d\n", status); return 1; }
    MIDIEndpointRef source{};
    unsigned matches{};
    for (ItemCount i = 0; i < MIDIGetNumberOfSources(); ++i) {
        auto candidate = MIDIGetSource(i);
        CFStringRef name{};
        if (MIDIObjectGetStringProperty(candidate, kMIDIPropertyName, &name) != noErr || !name) continue;
        if (CFStringCompare(name, CFSTR("The Three Body Solution"), 0) == kCFCompareEqualTo) {
            source = candidate;
            ++matches;
        }
        CFRelease(name);
    }
    if (matches != 1) { std::fprintf(stderr, "Expected one candidate source, found %u\n", matches); return 1; }
    status = MIDIPortConnectSource(port, source, nullptr);
    if (status != noErr) { std::fprintf(stderr, "MIDIPortConnectSource: %d\n", status); return 1; }
    mach_timebase_info_data_t timebase{};
    mach_timebase_info(&timebase);
    std::fprintf(out, "# mach timebase %u %u\n", timebase.numer, timebase.denom);
    std::fflush(out);
    std::puts("Connected to candidate source; capture ready.");
    std::fflush(stdout);
    sleep(1860);
    MIDIPortDisconnectSource(port, source);
    MIDIPortDispose(port);
    MIDIClientDispose(client);
    std::fclose(out);
}
