//! `libconcord_ios.a`: the Rust core as an iOS static library for a NetworkExtension packet
//! tunnel. The extension process links this archive and drives the core over the JSON-RPC
//! session of `concord-ffi`; the tunnel's interface is moved across a packet channel the
//! extension pumps from `NEPacketTunnelProvider.packetFlow`.

#![allow(
    unsafe_code,
    reason = "the exported C functions hand raw pointers and session ids to the host"
)]

mod abi;
mod core;
mod log;
mod platform;

pub use abi::{
    concord_ios_packet_channel_close, concord_ios_packet_channel_open, concord_ios_packet_read,
    concord_ios_packet_write, concord_start,
};
