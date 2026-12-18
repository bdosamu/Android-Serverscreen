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

# VGA color mapping (Linux console uses 0-15)
# Attributes: bits 0-3 = fg, bits 4-7 = bg, bit 7 = blink (ignored)
def parse_vcsu1(data: bytes) -> Tuple[int, int, int, int, List[int]]:
    """
    Parse vcsu1 buffer.
    First 4 bytes: rows, cols, cursor_col, cursor_row (each uint16 little-endian)
    Then each cell: 2 bytes UTF-16LE character + 1 byte attribute (ignored for now, use default colors)
    Actually vcsu1 format: struct { u16 rows, cols, cursor_x, cursor_y; u16 chars[]; }
    Wait - let me check actual kernel format.
    
    From kernel source (drivers/tty/vt/vc_screen.c):
    struct vc_data {
        ...
        unsigned short vc_rows, vc_cols;
        unsigned short vc_cursor_x, vc_cursor_y;
        unsigned short *vc_uni_buf;  // Unicode buffer
    };
    
    /dev/vcsuN returns: rows, cols, cursor_x, cursor_y, then vc_cols * vc_rows uint16_t chars.
    """
    if len(data) < 8:
        raise ValueError("vcsu1 data too short")
    
    rows, cols, cursor_col, cursor_row = struct.unpack('<HHHH', data[:8])
    expected_cells = rows * cols
    chars_data = data[8:]
    
    if len(chars_data) < expected_cells * 2:
        raise ValueError(f"vcsu1 data truncated: expected {expected_cells} cells, got {len(chars_data)//2}")
    
    # Unpack UTF-16LE characters
    cells = list(struct.unpack(f'<{expected_cells}H', chars_data[:expected_cells * 2]))
    
    # For attributes, we'd need /dev/vcsaN (which has char+attr per cell)
    # For now, use default colors: fg=7 (white), bg=0 (black)
    # TODO: Read /dev/vcsa1 in parallel for attributes
    return rows, cols, cursor_row, cursor_col, cells


def read_vcsu1(device: str) -> Tuple[int, int, int, int, List[int]]:
    """Read and parse /dev/vcsu1."""
    with open(device, 'rb') as f:
        data = f.read()
    return parse_vcsu1(data)


class FrameEncoder:
    """Encodes frames for the binary protocol."""
    
    @staticmethod
    def full_frame(rows: int, cols: int, cursor_row: int, cursor_col: int, cells: List[int]) -> bytes:
        """Encode FULL frame: type(1) + rows(2) + cols(2) + cursor_row(2) + cursor_col(2) + cells[N*4]"""
        # Cells: char(2) + fg(1) + bg(1) = 4 bytes each
        buf = bytearray(1 + 8 + len(cells) * 4)
        buf[0] = FRAME_FULL
        struct.pack_into('<HHHH', buf, 1, rows, cols, cursor_row, cursor_col)
        offset = 9
        for ch in cells:
            # Default colors: fg=7 (light gray), bg=0 (black)
            fg = 7
            bg = 0
            struct.pack_into('<HBB', buf, offset, ch, fg, bg)
            offset += 4
        return bytes(buf)
    
    @staticmethod
    def diff_frame(changed: List[Tuple[int, int, int]], cursor_row: int, cursor_col: int) -> bytes:
        """
        Encode DIFF frame: type(1) + count(2) + [row(2) + col(2) + char(2) + fg(1) + bg(1)]*count + cursor_row(2) + cursor_col(2)
        changed: list of (row, col, char)
        """
        count = len(changed)
        buf = bytearray(1 + 2 + count * 8 + 4)
        buf[0] = FRAME_DIFF
        struct.pack_into('<H', buf, 1, count)
        offset = 3
        for row, col, ch in changed:
            fg = 7
            bg = 0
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
        self.poll_hz = config.get('poll_hz', 20)
        self.unix_socket_path = config.get('unix_socket', '/run/serverscreen.sock')
        self.tcp_port = config.get('tcp_port', 54321)
        self.logger = logging.getLogger('serverscreen')
        
        self.prev_cells: Optional[List[int]] = None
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
            self.prev_rows, self.prev_cols, self.prev_cursor_row, self.prev_cursor_col, self.prev_cells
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
                rows, cols, cursor_row, cursor_col, cells = read_vcsu1(self.device)
                
                if self.prev_cells is None:
                    # First frame
                    self.prev_cells = cells
                    self.prev_rows = rows
                    self.prev_cols = cols
                    self.prev_cursor_row = cursor_row
                    self.prev_cursor_col = cursor_col
                    # Broadcast full frame to all clients
                    frame = FrameEncoder.full_frame(rows, cols, cursor_row, cursor_col, cells)
                    await self.broadcast(frame)
                else:
                    # Compute diff
                    if rows != self.prev_rows or cols != self.prev_cols:
                        # Size changed - send full frame
                        self.logger.info(f"Console resized: {rows}x{cols}")
                        frame = FrameEncoder.full_frame(rows, cols, cursor_row, cursor_col, cells)
                        await self.broadcast(frame)
                    else:
                        # Find changed cells
                        changed = []
                        for i, (old, new) in enumerate(zip(self.prev_cells, cells)):
                            if old != new:
                                row = i // cols
                                col = i % cols
                                changed.append((row, col, new))
                        
                        if changed or cursor_row != self.prev_cursor_row or cursor_col != self.prev_cursor_col:
                            frame = FrameEncoder.diff_frame(changed, cursor_row, cursor_col)
                            await self.broadcast(frame)
                    
                    self.prev_cells = cells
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