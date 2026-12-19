"""Native Rust anti-aliased polyphase windowed-sinc resampling tests (`live-audio-dsp`)."""

import array
import math

import numpy as np
import pytest

from xdive.audio.sources import resample


@pytest.mark.parametrize(("src", "dst"), [(48_000, 16_000), (48_000, 24_000), (24_000, 16_000), (44_100, 16_000)])
def test_downsample_pcm16_prefixes_preserve_exact_floor_length_and_dc(src, dst):
    samples = array.array("h", [12_345] * 12)
    for size in range(len(samples) + 1):
        pcm = samples[:size].tobytes()
        out = resample(pcm, src, dst)
        expected_samples = (size * dst) // src
        assert len(out) == expected_samples * 2
        if expected_samples > 0:
            vals = array.array("h")
            vals.frombytes(out)
            # Windowed-sinc preserves constant DC gain within 1 LSB.
            assert all(abs(v - 12_345) <= 1 for v in vals)


def test_downsample_24k_to_16k_crushes_aliasing_and_preserves_speech_band():
    # 10 kHz tone at 24 kHz is above 16 kHz Nyquist (8 kHz) -> must be attenuated by > 40 dB.
    t = np.arange(12_000, dtype=np.float64) / 24_000.0
    high = np.round(np.sin(2.0 * math.pi * 10_000.0 * t) * 0.8 * 32767.0).astype("<i2")
    down_high = np.frombuffer(resample(high.tobytes(), 24_000, 16_000), dtype="<i2").astype(np.float64) / 32768.0
    in_rms = float(np.sqrt(np.mean((high.astype(np.float64) / 32768.0) ** 2)))
    out_rms = float(np.sqrt(np.mean(down_high[400:-400] ** 2)))
    atten_db = 20.0 * math.log10(in_rms / max(out_rms, 1e-9))
    assert atten_db > 40.0, f"expected >40 dB anti-aliasing attenuation, got {atten_db:.2f} dB"

    # 1 kHz speech-band tone preserves amplitude within < 0.5%.
    speech = np.round(np.sin(2.0 * math.pi * 1_000.0 * t) * 0.6 * 32767.0).astype("<i2")
    down_speech = np.frombuffer(resample(speech.tobytes(), 24_000, 16_000), dtype="<i2").astype(np.float64) / 32768.0
    s_in_rms = float(np.sqrt(np.mean((speech[600:-600].astype(np.float64) / 32768.0) ** 2)))
    s_out_rms = float(np.sqrt(np.mean(down_speech[400:-400] ** 2)))
    assert abs(s_out_rms - s_in_rms) / s_in_rms < 0.005


@pytest.mark.parametrize("src", [24_000, 48_000])
def test_downsample_rejects_incomplete_pcm16(src):
    with pytest.raises(ValueError):
        resample(b"\x01\x00\x02", src, 16_000)
