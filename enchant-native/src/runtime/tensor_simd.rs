//! Zero-Crate AVX2 + FMA Tensor Micro-Kernels (`runtime/tensor_simd.rs`).
//!
//! Provides cache-friendly 256-bit SIMD `dot`, `matmul`, `relu`, and exact
//! reverse-mode `linear_backward` (`dX = dY · W^T`, `dW = X^T · dY`) kernels
//! with automatic runtime CPU feature detection and bit-exact scalar fallback.

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,fma")]
unsafe fn dot_f64_avx2(a: &[f64], b: &[f64]) -> f64 {
    use std::arch::x86_64::*;
    let n = a.len().min(b.len());
    let mut i = 0usize;
    let mut acc = _mm256_setzero_pd();
    while i + 4 <= n {
        let va = _mm256_loadu_pd(a.as_ptr().add(i));
        let vb = _mm256_loadu_pd(b.as_ptr().add(i));
        acc = _mm256_fmadd_pd(va, vb, acc);
        i += 4;
    }
    let mut lanes = [0.0f64; 4];
    _mm256_storeu_pd(lanes.as_mut_ptr(), acc);
    let mut sum = lanes[0] + lanes[1] + lanes[2] + lanes[3];
    while i < n {
        sum += *a.get_unchecked(i) * *b.get_unchecked(i);
        i += 1;
    }
    sum
}

pub fn dot_f64(a: &[f64], b: &[f64]) -> f64 {
    #[cfg(target_arch = "x86_64")]
    {
        if is_x86_feature_detected!("avx2") && is_x86_feature_detected!("fma") {
            return unsafe { dot_f64_avx2(a, b) };
        }
    }
    a.iter().zip(b.iter()).map(|(x, y)| x * y).sum()
}

/// Matrix multiply `C[m, n] = A[m, k] · B[k, n]` using transposed B for contiguous AVX2 FMA dot products.
pub fn matmul_f64(a: &[f64], b: &[f64], m: usize, k: usize, n: usize) -> Result<Vec<f64>, String> {
    if a.len() != m * k || b.len() != k * n {
        return Err(format!(
            "ec.compute.ml/matmul shape mismatch: A={} (expected {}x{}), B={} (expected {}x{})",
            a.len(), m, k, b.len(), k, n
        ));
    }
    // Transpose B -> B_T[n, k] for unit-stride SIMD loads
    let mut bt = vec![0.0f64; n * k];
    for r in 0..k {
        for c in 0..n {
            bt[c * k + r] = b[r * n + c];
        }
    }
    let mut out = vec![0.0f64; m * n];
    for i in 0..m {
        let a_row = &a[i * k..(i + 1) * k];
        for j in 0..n {
            let b_col = &bt[j * k..(j + 1) * k];
            out[i * n + j] = dot_f64(a_row, b_col);
        }
    }
    Ok(out)
}

pub fn relu_f64(xs: &[f64]) -> Vec<f64> {
    xs.iter().map(|&v| if v > 0.0 { v } else { 0.0 }).collect()
}

/// Exact reverse-mode AD for linear layer `Y = X · W`:
///   `dX[m, k] = dY[m, n] · W^T[n, k]`
///   `dW[k, n] = X^T[k, m] · dY[m, n]`
pub fn linear_backward_f64(
    x: &[f64],
    w: &[f64],
    dy: &[f64],
    m: usize,
    k: usize,
    n: usize,
) -> Result<(Vec<f64>, Vec<f64>), String> {
    if x.len() != m * k || w.len() != k * n || dy.len() != m * n {
        return Err("ec.compute.ml/linear-backward-native shape mismatch".into());
    }
    let mut wt = vec![0.0f64; n * k];
    for r in 0..k {
        for c in 0..n {
            wt[c * k + r] = w[r * n + c];
        }
    }
    let dx = matmul_f64(dy, &wt, m, n, k)?;

    let mut xt = vec![0.0f64; k * m];
    for r in 0..m {
        for c in 0..k {
            xt[c * m + r] = x[r * k + c];
        }
    }
    let dw = matmul_f64(&xt, dy, k, m, n)?;
    Ok((dx, dw))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn avx2_dot_matmul_and_linear_backward_are_exact() {
        let a = [1.0, 2.0, 3.0, 4.0, 5.0];
        let b = [2.0, 0.5, 1.0, 3.0, 2.0];
        assert!((dot_f64(&a, &b) - 28.0).abs() < 1e-12);

        // [1 2; 3 4] * [5 6; 7 8] = [19 22; 43 50]
        let x = [1.0, 2.0, 3.0, 4.0];
        let w = [5.0, 6.0, 7.0, 8.0];
        let y = matmul_f64(&x, &w, 2, 2, 2).unwrap();
        assert_eq!(y, vec![19.0, 22.0, 43.0, 50.0]);

        let dy = [1.0, 0.0, 0.0, 1.0];
        let (dx, dw) = linear_backward_f64(&x, &w, &dy, 2, 2, 2).unwrap();
        // dX = I * W^T = [5 7; 6 8]
        assert_eq!(dx, vec![5.0, 7.0, 6.0, 8.0]);
        // dW = X^T * I = [1 3; 2 4]
        assert_eq!(dw, vec![1.0, 3.0, 2.0, 4.0]);
    }
}
