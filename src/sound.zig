// SPDX-License-Identifier: AGPL-3.0-only
//! Tocar a animação: o quadro segue o relógio e a música acompanha.
const std = @import("std");
const c = @import("c");
const media = @import("media.zig");
const Audio = @import("ipv_reader.zig").Audio;
const Editor = @import("editor.zig").Editor;

const Clock = struct { start: u64, from: u64, fps: u32, lap: u64, shown: u32 };

pub const Player = struct {
    stream: ?*c.SDL_AudioStream = null,
    failed: bool = false,
    clock: ?Clock = null,
    last: ?u32 = null,

    fn open(self: *Player) bool {
        if (self.stream != null) return true;
        if (self.failed) return false;
        if (c.SDL_InitSubSystem(c.SDL_INIT_AUDIO)) {
            var spec = std.mem.zeroes(c.SDL_AudioSpec);
            spec.freq = media.audio_rate;
            spec.format = c.SDL_AUDIO_S16LE;
            spec.channels = 2;
            self.stream = c.SDL_OpenAudioDeviceStream(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, null, null);
        }
        self.failed = self.stream == null;
        return !self.failed;
    }

    /// Toca a música (já ajustada) do quadro `frame` até o quadro `until`.
    fn play(self: *Player, e: *Editor, frame: u64, until: u64) void {
        const pcm = e.pcm();
        if (pcm.len == 0) return;
        if (!self.open()) return e.say("Sem saída de áudio: {s}", .{c.SDL_GetError()});
        _ = c.SDL_ClearAudioStream(self.stream);
        const d = e.doc.?;
        const track = mix(e.a, pcm, d.audio.?, byteAt(d.frame_count, d.fps)) catch return;
        defer e.a.free(track);
        const from = byteAt(frame, d.fps);
        const end = @min(track.len, byteAt(until, d.fps));
        if (from < end) _ = c.SDL_PutAudioStreamData(self.stream, track[from..end].ptr, @intCast(end - from));
        _ = c.SDL_ResumeAudioStreamDevice(self.stream);
    }

    /// Parado, trocar de quadro toca só o pedaço dele (pra acertar a batida).
    fn scrub(self: *Player, e: *Editor) void {
        const d = e.doc.?;
        const current = d.layers.items[e.active].frame;
        const last = self.last orelse {
            self.last = current;
            return;
        };
        if (last == current) return;
        self.last = current;
        if (d.audio != null) self.play(e, current, current + 1);
    }

    pub fn update(self: *Player, e: *Editor, now: u64) void {
        const d = e.doc orelse return self.stop();
        if (!d.is_animation or d.frame_count == 0) return self.stop();
        if (!e.playing) {
            self.stop();
            return self.scrub(e);
        }
        const current = d.layers.items[e.active].frame;
        // começou, mudou a velocidade ou o usuário pulou de quadro: recomeça daqui
        if (self.clock == null or self.clock.?.fps != d.fps or self.clock.?.shown != current) {
            self.play(e, current, d.frame_count);
            self.clock = .{ .start = c.SDL_GetTicks(), .from = current, .fps = d.fps, .lap = 0, .shown = current };
            return;
        }
        const clock = &self.clock.?;
        const total = clock.from + (now -| clock.start) * d.fps / 1000;
        const lap = total / d.frame_count;
        const target: u32 = @intCast(total % d.frame_count);
        if (lap != clock.lap) {
            clock.lap = lap;
            self.play(e, target, d.frame_count);
        }
        if (target != current) {
            e.stepFrame(@as(i32, @intCast(target)) - @as(i32, @intCast(current)));
            e.invalidate();
            clock.shown = target;
        }
    }

    pub fn stop(self: *Player) void {
        if (self.clock == null) return;
        self.clock = null;
        self.last = null;
        if (self.stream) |x| _ = c.SDL_ClearAudioStream(x);
    }

    pub fn deinit(self: *Player) void {
        if (self.stream) |x| c.SDL_DestroyAudioStream(x);
        self.stream = null;
    }
};

/// A trilha como ela toca na animação: deslocada, cortada e no volume pedido,
/// com `len` bytes. O que não tem música é silêncio.
pub fn mix(a: std.mem.Allocator, pcm: []const u8, audio: Audio, len: usize) ![]u8 {
    const out = try a.alloc(u8, len / media.audio_frame * media.audio_frame);
    @memset(out, 0);
    const total: i64 = @intCast(pcm.len / media.audio_frame);
    const head = msToSamples(audio.head_ms);
    const end = total - msToSamples(audio.tail_ms);
    const offset = msToSamples(audio.offset_ms);
    for (0..out.len / media.audio_frame) |t| {
        const at = head + @as(i64, @intCast(t)) - offset;
        if (at < head or at >= end or at >= total) continue;
        for (0..2) |channel| {
            const in = std.mem.readInt(i16, pcm[@as(usize, @intCast(at)) * media.audio_frame + channel * 2 ..][0..2], .little);
            const v = std.math.clamp(@divTrunc(@as(i64, in) * audio.volume, 100), -32768, 32767);
            std.mem.writeInt(i16, out[t * media.audio_frame + channel * 2 ..][0..2], @intCast(v), .little);
        }
    }
    return out;
}

fn msToSamples(ms: i64) i64 {
    return @divTrunc(ms * media.audio_rate, 1000);
}

/// Posição (em bytes) do começo de um quadro no PCM.
pub fn byteAt(frame: u64, fps: u32) usize {
    return @intCast(frame * media.audio_rate / @max(1, fps) * media.audio_frame);
}
