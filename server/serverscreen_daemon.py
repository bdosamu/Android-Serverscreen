#!/usr/bin/env python3
"""
ServerScreen Daemon
Reads /dev/vcsu1 (Unicode console buffer), computes diffs, sends binary frames over Unix socket/TCP.
"""

import asyncio
import os
import struct
import socket
import yaml
import logging
import signal
import sys
from pathlib import Path
from typing import Optional, Tuple, List

# Frame types
FRAME_FULL = 0x01
FRAME_DIFF = 0x02
FRAME_PING = 0x03
FRAME_PONG = 0x04
FRAME_ERR = 0xFF

def read_console(vcsu_device: str, vcsa_device: str) -> Tuple[int, int, int, int, List[int], List[Tuple[int, int]]]:
    """Read the console screen.

    /dev/vcsuN contains only 4-byte native-endian Unicode values per cell
    (rows * cols * 4 bytes, no header). Screen dimensions and cursor position
    come from the 4-byte header of /dev/vcsaN: lines, columns, x, y.
    /dev/vcsaN also provides the character attributes for colors.
    """
    with open(vcsa_device, 'rb') as f:
        header = f.read(4)
        if len(header) < 4:
            raise ValueError(f"{vcsa_device} header too short")
        rows, cols, cursor_col, cursor_row = struct.unpack('<BBBB', header)
        if rows == 0 or cols == 0:
            raise ValueError(f"Invalid console size {rows}x{cols}")
        attr_data = f.read(rows * cols * 2)

    with open(vcsu_device, 'rb') as f:
        data = f.read()

    cell_count = rows * cols
    expected = cell_count * 4
    if len(data) < expected:
        raise ValueError(f"{vcsu_device} truncated: expected {expected} bytes, got {len(data)}")

    cells = list(struct.unpack(f'<{cell_count}I', data[:expected]))

    colors: List[Tuple[int, int]] = []
    have_attrs = len(attr_data) >= cell_count * 2
    if have_attrs:
        attrs = struct.unpack(f'<{cell_count}H', attr_data[:cell_count * 2])
    for i in range(cell_count):
        if have_attrs:
            attr = attrs[i] >> 8
            fg = attr & 0x0F
            bg = (attr >> 4) & 0x07
        else:
            fg, bg = 7, 0
        colors.append((fg, bg))

    return rows, cols, cursor_row, cursor_col, cells, colors


class FrameEncoder:
    """Encodes frames for the binary protocol."""
    
    @staticmethod
    def full_frame(rows: int, cols: int, cursor_row: int, cursor_col: int,
                   cells: List[int], colors: Optional[List[Tuple[int, int]]] = None) -> bytes:
        """Encode FULL frame: type(1) + rows(2) + cols(2) + cursor_row(2) + cursor_col(2) + cells[N*4]"""
        # Cells: char(2) + fg(1) + bg(1) = 4 bytes each
        buf = bytearray(1 + 8 + len(cells) * 4)
        buf[0] = FRAME_FULL
        struct.pack_into('<HHHH', buf, 1, rows, cols, cursor_row, cursor_col)
        offset = 9
        for i, ch in enumerate(cells):
            if colors is not None:
                fg, bg = colors[i]
            else:
                fg, bg = 7, 0
            # Protocol stores BMP UTF-16 code units; substitute for non-BMP.
            if ch > 0xFFFF or (0xD800 <= ch <= 0xDFFF):
                ch = ord('?')
            struct.pack_into('<HBB', buf, offset, ch, fg, bg)
            offset += 4
        return bytes(buf)
    
    @staticmethod
    def diff_frame(changed: List[Tuple[int, int, int, int, int]], cursor_row: int, cursor_col: int) -> bytes:
        """
        Encode DIFF frame: type(1) + count(2) + [row(2) + col(2) + char(2) + fg(1) + bg(1)]*count + cursor_row(2) + cursor_col(2)
        changed: list of (row, col, char, fg, bg)
        """
        count = len(changed)
        buf = bytearray(1 + 2 + count * 8 + 4)
        buf[0] = FRAME_DIFF
        struct.pack_into('<H', buf, 1, count)
        offset = 3
        for row, col, ch, fg, bg in changed:
            if ch > 0xFFFF or (0xD800 <= ch <= 0xDFFF):
                ch = ord('?')
            struct.pack_into('<HHHBB', buf, offset, row, col, ch, fg, bg)
            offset += 8
        struct.pack_into('<HH', buf, offset, cursor_row, cursor_col)
        return bytes(buf)
    
    @staticmethod
    def ping_frame() -> bytes:
        return bytes([FRAME_PING])
    
    @staticmethod
    def pong_frame() -> bytes:
        return bytes([FRAME_PONG])


class ConsoleDaemon:
    def __init__(self, config: dict):
        self.config = config
        self.device = config.get('console_device', '/dev/vcsu1')
        self.attr_device = config.get('attr_device', self.device.replace('vcsu', 'vcsa'))
        self.poll_hz = config.get('poll_hz', 20)
        self.unix_socket_path = config.get('unix_socket', '/run/serverscreen/serverscreen.sock')
        self.tcp_port = config.get('tcp_port', 54321)
        self.logger = logging.getLogger('serverscreen')
        
        self.prev_cells: Optional[List[int]] = None
        self.prev_colors: Optional[List[Tuple[int, int]]] = None
        self.prev_rows = 0
        self.prev_cols = 0
        self.server: Optional[asyncio.Server] = None
        self.unix_server: Optional[asyncio.Server] = None
        self.clients: List[asyncio.StreamWriter] = []
        self.running = False
    
    async def start(self):
        self.running = True
        
        # Start Unix socket server (preferred)
        try:
            # Remove stale socket
            if os.path.exists(self.unix_socket_path):
                os.unlink(self.unix_socket_path)
            self.unix_server = await asyncio.start_unix_server(
                self.handle_client, path=self.unix_socket_path
            )
            # Set permissions 0660
            os.chmod(self.unix_socket_path, 0o660)
            self.logger.info(f"Unix socket listening on {self.unix_socket_path}")
        except Exception as e:
            self.logger.warning(f"Unix socket failed: {e}, falling back to TCP")
            self.unix_server = None
        
        # Start TCP server (fallback)
        self.server = await asyncio.start_server(
            self.handle_client, '127.0.0.1', self.tcp_port
        )
        self.logger.info(f"TCP listening on 127.0.0.1:{self.tcp_port}")
        
        # Start polling loop
        asyncio.create_task(self.poll_loop())
        
        # Wait for servers
        await asyncio.gather(
            self.server.serve_forever() if self.server else asyncio.sleep(0),
            self.unix_server.serve_forever() if self.unix_server else asyncio.sleep(0),
        )
    
    async def handle_client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        addr = writer.get_extra_info('peername')
        self.logger.info(f"Client connected: {addr}")
        self.clients.append(writer)
        
        try:
            # Send full frame immediately on connect
            await self.send_full_frame(writer)
            
            # Handle incoming (PING/PONG)
            while self.running:
                data = await reader.read(1)
                if not data:
                    break
                frame_type = data[0]
                if frame_type == FRAME_PING:
                    writer.write(FrameEncoder.pong_frame())
                    await writer.drain()
                elif frame_type == FRAME_PONG:
                    pass  # Heartbeat response
        except Exception as e:
            self.logger.debug(f"Client error: {e}")
        finally:
            self.clients.remove(writer)
            writer.close()
            await writer.wait_closed()
            self.logger.info(f"Client disconnected: {addr}")
    
    async def send_full_frame(self, writer: asyncio.StreamWriter):
        if self.prev_cells is None:
            return
        frame = FrameEncoder.full_frame(
            self.prev_rows, self.prev_cols, self.prev_cursor_row, self.prev_cursor_col,
            self.prev_cells, self.prev_colors
        )
        writer.write(frame)
        await writer.drain()
    
    async def broadcast(self, data: bytes):
        dead = []
        for writer in self.clients:
            try:
                writer.write(data)
                await writer.drain()
            except Exception:
                dead.append(writer)
        for w in dead:
            self.clients.remove(w)
    
    async def poll_loop(self):
        interval = 1.0 / self.poll_hz
        while self.running:
            try:
                rows, cols, cursor_row, cursor_col, cells, colors = read_console(
                    self.device, self.attr_device
                )

                size_changed = (self.prev_cells is None
                                or rows != self.prev_rows
                                or cols != self.prev_cols)

                if size_changed:
                    if self.prev_cells is not None:
                        self.logger.info(f"Console resized: {rows}x{cols}")
                    frame = FrameEncoder.full_frame(rows, cols, cursor_row, cursor_col, cells, colors)
                    self.prev_cells = cells
                    self.prev_colors = colors
                    self.prev_rows = rows
                    self.prev_cols = cols
                    self.prev_cursor_row = cursor_row
                    self.prev_cursor_col = cursor_col
                    await self.broadcast(frame)
                else:
                    assert self.prev_colors is not None
                    changed = []
                    for i, (old, new) in enumerate(zip(self.prev_cells, cells)):
                        old_fg, old_bg = self.prev_colors[i]
                        new_fg, new_bg = colors[i]
                        if old != new or old_fg != new_fg or old_bg != new_bg:
                            row = i // cols
                            col = i % cols
                            changed.append((row, col, new, new_fg, new_bg))

                    if changed or cursor_row != self.prev_cursor_row or cursor_col != self.prev_cursor_col:
                        frame = FrameEncoder.diff_frame(changed, cursor_row, cursor_col)
                        await self.broadcast(frame)

                    self.prev_cells = cells
                    self.prev_colors = colors
                    self.prev_rows = rows
                    self.prev_cols = cols
                    self.prev_cursor_row = cursor_row
                    self.prev_cursor_col = cursor_col

            except Exception as e:
                self.logger.error(f"Poll error: {e}")
            
            await asyncio.sleep(interval)
    
    def stop(self):
        self.running = False
        if self.server:
            self.server.close()
        if self.unix_server:
            self.unix_server.close()
        # Clean up Unix socket
        if os.path.exists(self.unix_socket_path):
            try:
                os.unlink(self.unix_socket_path)
            except Exception:
                pass


def load_config(path: str) -> dict:
    with open(path) as f:
        return yaml.safe_load(f) or {}


def setup_logging(level: str):
    logging.basicConfig(
        level=getattr(logging, level.upper(), logging.INFO),
        format='%(asctime)s %(levelname)s %(name)s: %(message)s',
        datefmt='%Y-%m-%d %H:%M:%S'
    )


async def main():
    import argparse
    parser = argparse.ArgumentParser(description='ServerScreen Daemon')
    parser.add_argument('-c', '--config', default='/etc/serverscreen/config.yaml')
    args = parser.parse_args()
    
    config = load_config(args.config)
    setup_logging(config.get('log_level', 'INFO'))
    
    daemon = ConsoleDaemon(config)
    
    # Signal handling
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, daemon.stop)
    
    try:
        await daemon.start()
    except Exception as e:
        logging.error(f"Daemon error: {e}")
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(asyncio.run(main()))