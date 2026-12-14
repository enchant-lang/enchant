use crate::value::{HeapPayload, Value};

// ── Lock-free thread-local linear ByteBuf (`ec.buf/*`) ──────────────────────
thread_local! {
    static TL_BYTE_BUFS: std::cell::RefCell<Vec<Option<Vec<u8>>>> = const { std::cell::RefCell::new(Vec::new()) };
}

pub(crate) fn tl_buf_new(cap: usize) -> i64 {
    TL_BYTE_BUFS.with(|cell| {
        let mut slots = cell.borrow_mut();
        for (i, slot) in slots.iter_mut().enumerate() {
            if slot.is_none() {
                *slot = Some(Vec::with_capacity(cap));
                return i as i64;
            }
        }
        let id = slots.len();
        slots.push(Some(Vec::with_capacity(cap)));
        id as i64
    })
}

pub(crate) fn tl_buf_push(id: i64, v: &Value) -> Result<(), String> {
    TL_BYTE_BUFS.with(|cell| {
        let mut slots = cell.borrow_mut();
        let slot = slots
            .get_mut(id as usize)
            .and_then(|o| o.as_mut())
            .ok_or_else(|| format!("ec.buf/push!: invalid or frozen buffer id {}", id))?;
        if let Some(h) = v.as_heap() {
            if let HeapPayload::Bytes { buf, start, len } = &h.payload {
                slot.extend_from_slice(&buf[*start as usize..(*start + *len) as usize]);
                return Ok(());
            }
        }
        crate::ec_vm::push_value_str_bytes(v, slot);
        Ok(())
    })
}

pub(crate) fn tl_buf_push_u8(id: i64, byte: u8) -> Result<(), String> {
    TL_BYTE_BUFS.with(|cell| {
        let mut slots = cell.borrow_mut();
        let slot = slots
            .get_mut(id as usize)
            .and_then(|o| o.as_mut())
            .ok_or_else(|| format!("ec.buf/push-u8!: invalid or frozen buffer id {}", id))?;
        slot.push(byte);
        Ok(())
    })
}

fn tl_buf_len(id: i64) -> Result<usize, String> {
    TL_BYTE_BUFS.with(|cell| {
        let slots = cell.borrow();
        let slot = slots
            .get(id as usize)
            .and_then(|o| o.as_ref())
            .ok_or_else(|| format!("ec.buf/len: invalid or frozen buffer id {}", id))?;
        Ok(slot.len())
    })
}

pub(crate) fn tl_buf_take(id: i64) -> Result<Vec<u8>, String> {
    TL_BYTE_BUFS.with(|cell| {
        let mut slots = cell.borrow_mut();
        slots
            .get_mut(id as usize)
            .and_then(|o| o.take())
            .ok_or_else(|| format!("ec.buf/freeze: invalid or already-frozen buffer id {}", id))
    })
}

pub(crate) fn dispatch(name: &str, args: &[Value]) -> Result<Option<Value>, String> {
    let result = match name {
        "ec.buf/new" => {
            let cap = args.first().and_then(|v| v.as_int()).unwrap_or(64).clamp(0, 64 * 1024 * 1024) as usize;
            let id = tl_buf_new(cap);
            Value::int(id)
        }
        "ec.buf/push!" => {
            let id = args.first().and_then(|v| v.as_int())
                .ok_or_else(|| "ec.buf/push! requires (buf-id val)".to_string())?;
            let val = args.get(1)
                .ok_or_else(|| "ec.buf/push! requires (buf-id val)".to_string())?;
            tl_buf_push(id, val)?;
            Value::int(id)
        }
        "ec.buf/push-u8!" => {
            let id = args.first().and_then(|v| v.as_int())
                .ok_or_else(|| "ec.buf/push-u8! requires (buf-id byte)".to_string())?;
            let b = args.get(1).and_then(|v| v.as_int())
                .ok_or_else(|| "ec.buf/push-u8! requires integer byte".to_string())?;
            tl_buf_push_u8(id, (b & 0xff) as u8)?;
            Value::int(id)
        }
        "ec.buf/len" => {
            let id = args.first().and_then(|v| v.as_int())
                .ok_or_else(|| "ec.buf/len requires buf-id".to_string())?;
            Value::int(tl_buf_len(id)? as i64)
        }
        "ec.buf/freeze" => {
            let id = args.first().and_then(|v| v.as_int())
                .ok_or_else(|| "ec.buf/freeze requires buf-id".to_string())?;
            let raw = tl_buf_take(id)?;
            let st = String::from_utf8(raw).map_err(|e| format!("ec.buf/freeze: invalid utf8: {}", e))?;
            Value::string(&st)
        }
        "ec.buf/freeze-bytes" => {
            let id = args.first().and_then(|v| v.as_int())
                .ok_or_else(|| "ec.buf/freeze-bytes requires buf-id".to_string())?;
            let raw = tl_buf_take(id)?;
            Value::bytes(&raw)
        }
        _ => return Ok(None),
    };
    Ok(Some(result))
}

#[cfg(test)]
mod byte_buf_tests {
    use super::*;

    #[test]
    fn linear_byte_buf_push_and_freeze_roundtrip() {
        let id = tl_buf_new(32);
        tl_buf_push(id, &Value::string("hi")).unwrap();
        tl_buf_push_u8(id, b' ').unwrap();
        tl_buf_push(id, &Value::string("enchant world")).unwrap();
        assert_eq!(tl_buf_len(id).unwrap(), 16);
        let frozen = tl_buf_take(id).unwrap();
        assert_eq!(frozen, b"hi enchant world");
        // Linear consumption: second freeze must fail
        assert!(tl_buf_take(id).is_err());
    }
}
