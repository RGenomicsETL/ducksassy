# Rducksassy 0.1.0

- Build and load the stable C API v1 `ducksassy` extension with the CRAN
  `duckdb` package (`>= 1.5.6`).
- Sign the bundled extension at install time with an ephemeral RSA-2048 key
  (retaining only the public key) and, on DuckDB `>= 2.0.0`, load it through a
  temporary local DuckDB extension repository so `allow_unsigned_extensions`
  stays `false`.
- Provide `rducksassy_connect()`, `rducksassy_duckdb_config()`, and
  `rducksassy_load()` for approximate text, DNA, IUPAC and CRISPR guide search
  from SQL, including text and packed CIGAR output.
- Compile the bundled C and Rust sources offline with runtime selection of the
  scalar, AVX2, AVX-512 or NEON search backend.
- Build webR side modules and native Windows ARM64 extension binaries.
