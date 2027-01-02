// channel.h: the Wayland socket of dom0's screen, and memory that it can read, through virtio-gpu's cross-domain context. What guest/wayland.h asks for as Link and Memory.
// The words on the way are those of cross_domain_protocol.rs in the public library rutabaga_gfx (BSD), which the preview's host is built on.
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include "../guest/wayland.h"
#include "vgpu.h"

class Channel;
class Pictures : public Memory {                // pieces of our own pages. Kept for ever and used again: dom0 may still have them mapped
public:
    explicit Pictures(Gpu &gpu) : gpu(gpu) {}
    size_t most() override { return gpu.blob_most(); }
    bool make(size_t size, Piece *out) override;
    void wrote(const Piece &, size_t, size_t) override {}       // it's the same memory
private:
    friend class Channel;
    struct Kept { Pages pages; uint32_t blob = 0; bool used = false; };
    Gpu &gpu;
    uint32_t context = 0;
    std::vector<Kept> kept;                     // Piece::file is the place in here, from 1
};

class Channel : public Link {
public:
    Channel(Gpu &gpu, Pictures &pictures) : gpu(gpu), pictures(pictures) {}
    bool connect() override;                    // starts the device anew
    void *event() override { return gpu.hw.event(); }
    size_t most() override;
    void send(const uint32_t *files, size_t count, const void *bytes, size_t n) override;
    bool hear(std::vector<std::string> *letters, std::vector<uint8_t> *bytes) override;
    // How a blob has to be asked for so that the host makes a file of it. Hosts differ, so each way is tried until the first picture has gone out; then it's fixed
    static const std::vector<uint32_t> WAYS;
    size_t way = 0;
    bool fixed = false;
    std::vector<Gpu::Cap> caps;
private:
    Gpu &gpu;
    Pictures &pictures;
    uint32_t context = 0;
    Pages query, heard;
    uint64_t ticket = 0;
    void listen();
};
