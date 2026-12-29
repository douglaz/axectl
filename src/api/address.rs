//! Bitcoin payout address checks, so that a typo or an unset variable never reaches a miner.

use anyhow::{Result, ensure};
use sha2::{Digest, Sha256};

/// Refuse a payout address that is not a well-formed Bitcoin address with a valid checksum.
pub fn ensure_payout_address(address: &str) -> Result<()> {
    ensure!(
        is_segwit(address) || is_base58(address),
        "'{address}' is not a valid Bitcoin address, nothing was sent. For a pool that uses other user names, set stratumUser with update-settings"
    );
    Ok(())
}

/// Bech32 (version 0) or bech32m (version 1, Taproot) address: BIP 173 and BIP 350.
fn is_segwit(address: &str) -> bool {
    const CHARSET: &str = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
    const GENERATORS: [usize; 5] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3];

    let lower = address.to_ascii_lowercase();
    if address != lower && address != address.to_ascii_uppercase() {
        return false;
    }
    let Some((prefix, data)) = lower.rsplit_once('1') else {
        return false;
    };
    if !matches!(prefix, "bc" | "tb" | "bcrt") {
        return false;
    }
    let Some(values) = data
        .chars()
        .map(|c| CHARSET.find(c))
        .collect::<Option<Vec<_>>>()
    else {
        return false;
    };
    let expanded_prefix = prefix
        .bytes()
        .map(|b| usize::from(b >> 5))
        .chain([0])
        .chain(prefix.bytes().map(|b| usize::from(b & 31)));
    let checksum = expanded_prefix
        .chain(values.iter().copied())
        .fold(1, |sum, value| {
            let shifted = ((sum & 0x1ff_ffff) << 5) ^ value;
            GENERATORS
                .iter()
                .enumerate()
                .filter(|(bit, _)| (sum >> (25 + bit)) & 1 == 1)
                .fold(shifted, |acc, (_, generator)| acc ^ generator)
        });
    // Version, then a 20-byte (32 chars, 0 pad bits) or 32-byte (52 chars, 4 zero pad bits
    // in the final 5-bit group per BIP 173 / BIP 350) program, then 6 checksum characters.
    let valid_padding = values.len() == 39 || (values.len() == 59 && values[52] & 0x0f == 0);
    valid_padding
        && matches!(
            (values.first(), values.len(), checksum),
            (Some(0), 39 | 59, 1) | (Some(1), 59, 0x2bc830a3)
        )
}

/// Base58Check P2PKH or P2SH address, mainnet or testnet.
fn is_base58(address: &str) -> bool {
    const ALPHABET: &str = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

    let mut bytes = [0u8; 25];
    for c in address.chars() {
        let Some(mut carry) = ALPHABET.find(c) else {
            return false;
        };
        for byte in bytes.iter_mut().rev() {
            carry += usize::from(*byte) * 58;
            *byte = (carry & 0xff) as u8;
            carry >>= 8;
        }
        if carry != 0 {
            return false;
        }
    }
    // Each leading zero byte is written as one '1'.
    let leading_ones = address.bytes().take_while(|b| *b == b'1').count();
    let leading_zeros = bytes.iter().take_while(|b| **b == 0).count();
    let (payload, checksum) = bytes.split_at(21);
    leading_ones == leading_zeros
        && matches!(payload[0], 0x00 | 0x05 | 0x6f | 0xc4)
        && Sha256::digest(Sha256::digest(payload))[..4] == *checksum
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_payout_address_checksums() {
        for valid in [
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4",
            "BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4",
            "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0",
            "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7",
            "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2",
            "3J98t1WpEZ73CNmQviecrnyiWrnqRhWNLy",
        ] {
            assert!(ensure_payout_address(valid).is_ok(), "{valid}");
        }
        for invalid in [
            "",
            " ",
            "bc1",
            "bc1qnew",
            // one character changed
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t5",
            "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN3",
            // mixed case
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3T4",
            // version 0 with the bech32m checksum (BIP 350)
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kemeawh",
            // leading '1' lost
            "BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2",
            // worker name already appended
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4.miner",
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4 ",
            // valid checksum, non-zero padding bits in 32-byte witness program
            "bc1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpkp59k4",
            "bc1pqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqpuk5vwf",
        ] {
            assert!(ensure_payout_address(invalid).is_err(), "'{invalid}'");
        }
    }
}
