# SPDX-FileCopyrightText: 2026 James Harton
#
# SPDX-License-Identifier: Apache-2.0

# `:linux` tests need ffmpeg's V4L2 input, which only exists there.
linux_only = if match?({:unix, :linux}, :os.type()), do: [], else: [:linux]

# Every `assert_receive` here waits on another process - the sensor, its hub,
# the runtime - so the default 100 ms is a race under load, not an upper bound.
ExUnit.start(exclude: [:ffmpeg] ++ linux_only, assert_receive_timeout: 5_000)
