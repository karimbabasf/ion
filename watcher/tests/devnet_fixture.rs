//! Acceptance 6: the real MXE's output on devnet decrypts with the watcher's code. The program
//! agent sealed a live Stop and the Secret to a published TEST X25519 key (program/deploy.json
//! `fixture`); the accounts were captured from devnet into tests/fixtures/devnet-fixture.json.

use base64::Engine;
use ion_watcher::{
    accounts::{parse_config, parse_secret, parse_stop, SECRET_STORED, STOP_LIVE},
    config::ACTIVE,
    hl::Meta,
    network::Hl,
    keys::{open_pair, Seed},
    rescue::RescueCipher,
    state::{Core, StopPlain},
};
use serde_json::Value;
use x25519_dalek::{PublicKey, StaticSecret};

fn fixture() -> Value {
    serde_json::from_str(include_str!("fixtures/devnet-fixture.json")).unwrap()
}

fn h32(v: &Value) -> [u8; 32] {
    hex::decode(v.as_str().unwrap()).unwrap().try_into().unwrap()
}

/// deploy.json writes u64s above 2^53 as strings.
fn num(v: &Value) -> u64 {
    v.as_u64().unwrap_or_else(|| v.as_str().unwrap().parse().unwrap())
}

fn data(f: &Value, name: &str) -> Vec<u8> {
    base64::engine::general_purpose::STANDARD.decode(f["accounts"][name]["data_b64"].as_str().unwrap()).unwrap()
}

#[test]
fn devnet_sealed_stop_and_secret_decrypt_with_the_test_key() {
    let f = fixture();
    let test_key = StaticSecret::from(h32(&f["test_x25519_priv"]));
    assert_eq!(PublicKey::from(&test_key).to_bytes(), h32(&f["test_x25519_pub"]));
    let mxe = h32(&f["mxe_x25519"]);
    let cipher = RescueCipher::from_shared_secret(&test_key.diffie_hellman(&PublicKey::from(mxe)).to_bytes());
    let epoch = f["watcher_epoch"].as_u64().unwrap() as u32;

    let stop = parse_stop(&data(&f, "stop")).expect("Stop layout");
    assert_eq!(stop.status, STOP_LIVE);
    assert_eq!(stop.sealed_epoch, epoch);
    let e = open_pair(&cipher, &stop.sealed, stop.sealed_nonce, stop.sealed_index as usize).expect("decrypts to two u128s");
    let plain = StopPlain::unpack(e).expect("sealed packing");
    let x = &f["expected_stop"];
    assert_eq!(
        plain,
        StopPlain {
            key_id: num(&x["key_id"]),
            coin: num(&x["coin"]) as u8,
            is_buy: x["is_buy"].as_bool().unwrap(),
            above: x["above"].as_bool().unwrap(),
            reduce_only: x["reduce_only"].as_bool().unwrap(),
            trigger: num(&x["trigger"]),
            size: num(&x["size"]),
        }
    );

    let secret = parse_secret(&data(&f, "secret")).expect("Secret layout");
    assert_eq!(secret.status, SECRET_STORED);
    assert_eq!(secret.sealed_epoch, epoch);
    let seed = Seed::from_elements(open_pair(&cipher, &secret.sealed, secret.sealed_nonce, 0).unwrap());
    assert!(seed == Seed::from_elements(open_pair(&cipher, &secret.sealed, secret.sealed_nonce, 0).unwrap()));
    let want = hex::decode(f["expected_seed"].as_str().unwrap()).unwrap();
    assert!(seed == Seed::from_elements([u128::from_le_bytes(want[..16].try_into().unwrap()), u128::from_le_bytes(want[16..].try_into().unwrap())]));
}

/// The same accounts through the watcher's state machine, as the enclave would see them if the
/// TEST key were its own: Config names it, the seed comes up ready, the stop arms with a key.
#[test]
fn devnet_accounts_drive_the_core_to_armed() {
    let f = fixture();
    let mut core = Core::new(StaticSecret::from(h32(&f["test_x25519_priv"])), h32(&f["mxe_x25519"]));
    let cfg = parse_config(&data(&f, "config")).expect("Config layout");
    assert_eq!(cfg.watcher_x25519, h32(&f["test_x25519_pub"]));
    assert_eq!(cfg.coins.first().map(|c| (c.name.as_str(), c.hl_asset)), Some(("BTC", 3)));
    // The venue's meta as testnet serves it (BTC is asset 3 there).
    let names: Vec<String> = cfg.coins.iter().map(|c| c.name.clone()).collect();
    let ids: Vec<u32> = cfg.coins.iter().map(|c| c.hl_asset).collect();
    core.set_meta(Meta {
        sz_decimals: names.iter().map(|n| (n.clone(), 5)).collect(),
        asset: names.into_iter().zip(ids).collect(),
    });
    core.on_config(cfg);
    core.on_secret(parse_secret(&data(&f, "secret")).unwrap());
    assert_eq!(core.secret_state(), "ready");
    let addr = bs58::decode(f["accounts"]["stop"]["address"].as_str().unwrap()).into_vec().unwrap().try_into().unwrap();
    if ACTIVE.hl == Hl::Testnet {
        assert_eq!(core.on_stop(addr, parse_stop(&data(&f, "stop"))), None);
        assert_eq!(core.armed(), 1);
    } else {
        // A staging or mainnet image refuses this real devnet Config: its asset ids are testnet's.
        assert_eq!(core.on_stop(addr, parse_stop(&data(&f, "stop"))), Some("coin refused"));
        assert_eq!(core.armed(), 0);
        assert!(core.refused_coins().iter().any(|(c, _)| c == "BTC"));
    }
}
