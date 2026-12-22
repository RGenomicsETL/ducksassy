# Sign a DuckDB extension file with an ephemeral RSA-2048 key generated for
# this installation. Only the signed extension and the base64 DER public key
# are written; the private key is discarded after signing.
#
# DuckDB verifies an extension by hashing every byte before the trailing
# 256-byte signature field in 1 MiB segments with SHA-256, then signing the
# concatenated segment digests with RSA-2048 PKCS#1 v1.5 SHA-256.

rducksassy_sign_extension_bytes <- function(raw_bytes) {
  n <- length(raw_bytes)
  if (n < 512L) {
    stop(
      "Extension file is smaller than the 512-byte DuckDB metadata footer.",
      call. = FALSE
    )
  }
  version_field <- raw_bytes[seq.int(n - 256L - 32L + 1L, n - 256L)]
  if (!identical(version_field[[1L]], charToRaw("4")) ||
      !identical(version_field[[2L]], as.raw(0L))) {
    stop(
      "Extension file does not end in a valid DuckDB v4 metadata footer.",
      call. = FALSE
    )
  }
  trailing <- raw_bytes[seq.int(n - 256L + 1L, n)]
  if (any(trailing != as.raw(0L))) {
    stop("Extension file already carries a signature.", call. = FALSE)
  }

  body <- raw_bytes[seq_len(n - 256L)]
  seg_size <- 1024L * 1024L
  starts <- seq.int(1L, length(body), by = seg_size)
  seg_digests <- unlist(lapply(starts, function(s) {
    e <- min(s + seg_size - 1L, length(body))
    as.raw(openssl::sha256(body[s:e]))
  }), use.names = FALSE)

  key <- openssl::rsa_keygen(2048L)
  pubkey <- as.list(key)$pubkey
  sig <- openssl::signature_create(seg_digests, hash = openssl::sha256, key = key)
  if (length(sig) != 256L) {
    stop("Expected a 256-byte RSA-2048 signature.", call. = FALSE)
  }
  if (!isTRUE(openssl::signature_verify(seg_digests, sig, hash = openssl::sha256, pubkey = pubkey))) {
    stop("Generated extension signature failed verification.", call. = FALSE)
  }
  pub_b64 <- openssl::base64_encode(openssl::write_der(pubkey))
  list(bytes = c(body, sig), public_key = pub_b64)
}

rducksassy_write_atomic <- function(path, writer) {
  tmp <- paste0(path, ".tmp")
  unlink(tmp)
  on.exit(unlink(tmp), add = TRUE)
  writer(tmp)
  if (file.exists(path)) {
    unlink(path)
    if (file.exists(path)) {
      stop("Could not replace ", path, call. = FALSE)
    }
  }
  if (!file.rename(tmp, path)) {
    stop("Could not move ", tmp, " to ", path, call. = FALSE)
  }
  invisible(path)
}

rducksassy_sign_extension <- function(in_file, out_file, public_key_file) {
  if (!file.exists(in_file)) {
    stop("Built extension not found: ", in_file, call. = FALSE)
  }
  raw_bytes <- readBin(in_file, "raw", n = file.info(in_file)$size)
  signed <- rducksassy_sign_extension_bytes(raw_bytes)
  rducksassy_write_atomic(out_file, function(tmp) {
    writeBin(signed$bytes, tmp, useBytes = TRUE)
  })
  rducksassy_write_atomic(public_key_file, function(tmp) {
    writeLines(signed$public_key, tmp, useBytes = TRUE)
  })
  invisible(list(extension = out_file, public_key = public_key_file))
}
