# DeVpn — Decentralized VPN on Solana

DeVpn is a decentralized VPN where community-run nodes earn DVPN tokens for routing encrypted WireGuard traffic. The control plane never touches user traffic — logging is architecturally impossible.

## How It Works

User connects directly to Provider via WireGuard. The Control Plane is a registry/coordinator ONLY — it never relays traffic.

## Provider Node

The provider agent (dvpn-provider.py) turns any Linux device into a VPN exit node.

### Requirements
- Raspberry Pi 4/5 or any Linux machine
- Ethernet connection (wired preferred)
- Port forwarding on 51820 (UDP)

### Install
1. Create a free account at https://devpn.org
2. Provider Dashboard then Add DIY Node
3. Run the install command and node goes live in 60 seconds

### Files
- dvpn-provider.py — Provider agent v4.0.4
- install-provider.sh — One-liner install script
- first-boot.sh — First boot provisioning for pre-flashed SD cards

## Network
- 17 nodes across 6 countries
- Daily DVPN token payouts
- On-chain staking with 10 percent APY
- iOS, Windows, and Android apps

## Token
- DVPN on Solana Mainnet
- Mint: 9CFmdd91zNnGenhb4mDurHQqHT4BejVW5DYruJdKfPqf
- 1B fixed supply, mint authority revoked

## Links
- https://devpn.org
- https://x.com/DeVpnsocial
- https://discord.gg/GwNxjwVrR
- https://t.me/DeVpn

MIT License — DVPN LLC 2026
