//! Attestation documents from the Nitro Secure Module (/dev/nsm). The document is a COSE_Sign1
//! signed by AWS's Nitro PKI; it carries the PCRs of the running image and the three fields the
//! caller supplies (public_key, nonce, user_data). Feature `local` has no NSM and returns an error.

#[cfg(not(feature = "local"))]
pub fn attestation(public_key: &[u8], nonce: &[u8], user_data: Option<&[u8]>) -> Result<Vec<u8>, String> {
    use aws_nitro_enclaves_nsm_api::api::{Request, Response};
    use aws_nitro_enclaves_nsm_api::driver::{nsm_exit, nsm_init, nsm_process_request};
    use serde_bytes::ByteBuf;

    let fd = nsm_init();
    if fd < 0 {
        return Err("nsm_init failed".into());
    }
    let req = Request::Attestation {
        user_data: user_data.map(ByteBuf::from),
        nonce: Some(ByteBuf::from(nonce)),
        public_key: Some(ByteBuf::from(public_key)),
    };
    let res = nsm_process_request(fd, req);
    nsm_exit(fd);
    match res {
        Response::Attestation { document } => Ok(document),
        Response::Error(e) => Err(format!("nsm error {e:?}")),
        _ => Err("unexpected nsm response".into()),
    }
}

#[cfg(feature = "local")]
pub fn attestation(_public_key: &[u8], _nonce: &[u8], _user_data: Option<&[u8]>) -> Result<Vec<u8>, String> {
    Err("no_nsm".into())
}

/// The `timestamp` (ms since the epoch) inside an attestation document's signed payload.
pub fn doc_timestamp_ms(doc: &[u8]) -> Option<u64> {
    use serde_cbor::Value;
    let v: Value = serde_cbor::from_slice(doc).ok()?;
    let arr = match v {
        Value::Array(a) => a,
        Value::Tag(_, b) => match *b {
            Value::Array(a) => a,
            _ => return None,
        },
        _ => return None,
    };
    let Value::Bytes(payload) = arr.get(2)? else { return None };
    let Value::Map(m) = serde_cbor::from_slice::<Value>(payload).ok()? else { return None };
    match m.get(&Value::Text("timestamp".into()))? {
        Value::Integer(t) => u64::try_from(*t).ok(),
        _ => None,
    }
}
