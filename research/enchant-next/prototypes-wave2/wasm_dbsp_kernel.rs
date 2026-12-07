#![no_std]
use core::panic::PanicInfo;

#[panic_handler]
fn panic(_: &PanicInfo) -> ! { loop {} }

// Minimal flat bitemporal datom log + O(|delta|) DBSP group-sum in pure no_std wasm32!
static mut GROUP_TOTALS: [i64; 64] = [0; 64];
static mut TX_LOG_GROUP: [u32; 1024] = [0; 1024];
static mut TX_LOG_DELTA: [i64; 1024] = [0; 1024];
static mut TX_COUNT: usize = 0;

#[no_mangle]
pub extern "C" fn dbsp_apply_delta(group_id: u32, amount: i64, weight: i64) -> i64 {
    unsafe {
        let g = (group_id as usize) & 63;
        let d = amount * weight;
        GROUP_TOTALS[g] += d;
        if TX_COUNT < 1024 {
            TX_LOG_GROUP[TX_COUNT] = g as u32;
            TX_LOG_DELTA[TX_COUNT] = d;
            TX_COUNT += 1;
        }
        GROUP_TOTALS[g]
    }
}

#[no_mangle]
pub extern "C" fn dbsp_as_of(group_id: u32, max_tx: usize) -> i64 {
    unsafe {
        let g = (group_id as usize) & 63;
        let n = if max_tx < TX_COUNT { max_tx } else { TX_COUNT };
        let mut acc = 0i64;
        let mut i = 0;
        while i < n {
            if TX_LOG_GROUP[i] as usize == g {
                acc += TX_LOG_DELTA[i];
            }
            i += 1;
        }
        acc
    }
}
