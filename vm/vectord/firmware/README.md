# Firmware

The firmware is Vector property and is not in this repository. By default the build does not embed it:
the bridges read it at runtime from the files named in `JCAN_FW_MAIN` / `JCAN_FW_FPGA`.
Extract the files from your own Vector driver installation with `tools/vector-fw-extract.py`, see `docs/firmware.md`.

Only for local use: put `vn1640a_main_fw.bin` and `vn1640a_fpga.bin` here and configure with `-DJCAN_EMBED_FIRMWARE=ON`.
Such a binary contains the firmware and must not be distributed.
