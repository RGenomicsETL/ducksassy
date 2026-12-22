library(Rducksassy)

local({
  con <- rducksassy_connect()
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)

  found <- DBI::dbGetQuery(con, "
    SELECT sassy_contains('timeout', 'request timedout', 1, 'ascii', false) AS found")
  stopifnot(isTRUE(found$found))

  hits <- DBI::dbGetQuery(con, "
    SELECT * FROM sassy_grep('timeout', 'request timedout timeout', 1) LIMIT 1")
  stopifnot(nrow(hits) == 1L, hits$cost <= 1L)

  guides <- DBI::dbGetQuery(con, "
    SELECT len(sassy_crispr_matches('ACGTNGG', 'TTACGTAGGTT', 0)) AS n,
           sassy_crispr_matches('ACGTNGG', 'TTACGTAGGTT', 0,
             3, false, 0.2, false, 'packed')[1].cigar_ops AS cigar_ops")
  stopifnot(as.numeric(guides$n) == 1, identical(as.numeric(guides$cigar_ops[[1]]), 119))

  backends <- DBI::dbGetQuery(con, "SELECT * FROM sassy_backend_info()")
  stopifnot(sum(backends$selected) == 1L)
})

# Version-directory helper matches DuckDB's ExtensionHelper::GetVersionDirectoryName().
local({
  version_dir <- getFromNamespace("rducksassy_repository_version_dir", "Rducksassy")
  stopifnot(
    identical(version_dir("v2.0.0", "abc123"), "v2.0.0"),
    identical(version_dir("2.1.0-alpha56621", "abc123"), "v2.1.0-alpha56621"),
    identical(version_dir("v2.1.0-dev42", "abc123"), "abc123")
  )

  cfg <- rducksassy_duckdb_config(list(threads = "1"))
  stopifnot(identical(cfg$threads, "1"))
  bad <- tryCatch(rducksassy_duckdb_config(list(1)), error = identity)
  stopifnot(inherits(bad, "error"))
})

# On DuckDB >= 2.0.0, Rducksassy loads its installation-signed extension via a
# temporary local extension repository without enabling unsigned extensions.
if (utils::packageVersion("duckdb") >= "2.0.0") local({
  bundled <- getFromNamespace("rducksassy_bundled_extension_path", "Rducksassy")()
  pub_key <- getFromNamespace("rducksassy_read_public_key", "Rducksassy")(bundled)
  load_repo <- getFromNamespace("rducksassy_load_from_repository", "Rducksassy")
  stopifnot(is.character(pub_key), length(pub_key) == 1L, grepl("^[A-Za-z0-9+/]+=*$", pub_key))

  setting <- function(con, name) {
    DBI::dbGetQuery(con, sprintf("SELECT current_setting('%s') AS v", name))$v[[1L]]
  }
  sassy_count_fn <- function(con) {
    DBI::dbGetQuery(con, "SELECT count(*) AS n FROM duckdb_functions() WHERE starts_with(function_name, 'sassy_')")$n
  }
  repositories <- function(con) {
    DBI::dbGetQuery(con, "SELECT repository_name FROM duckdb_extension_repositories()")$repository_name
  }
  staged <- function() {
    list.files(file.path(tempdir(), "rducksassy"), pattern = "^repository-")
  }
  connect_with <- function(config) {
    DBI::dbConnect(duckdb::duckdb(config = config, shared_home = FALSE))
  }

  # Default connect keeps unsigned extensions disabled and does not load httpfs.
  con <- connect_with(rducksassy_duckdb_config(list(threads = "2")))
  on.exit(DBI::dbDisconnect(con, shutdown = TRUE), add = TRUE)
  stopifnot(isFALSE(setting(con, "allow_unsigned_extensions")))
  ext_dir <- setting(con, "extension_directory")
  builtin <- repositories(con)

  rducksassy_load(con)
  stopifnot(
    sassy_count_fn(con) > 0,
    identical(setting(con, "extension_directory"), ext_dir),
    identical(repositories(con), builtin),
    identical(list.files(setting(con, "extension_repository_directory")), character()),
    identical(staged(), character())
  )
  loaded_exts <- DBI::dbGetQuery(con, "SELECT extension_name FROM duckdb_extensions() WHERE loaded")$extension_name
  stopifnot("ducksassy" %in% loaded_exts, !"httpfs" %in% loaded_exts)

  # Default access ('undecided' in 2.0.0, 'hosts' in 2.0.1+) transitions to 'allowed'.
  con_default <- connect_with(list(extension_repository_directory = tempfile("rducksassy-reg-")))
  on.exit(DBI::dbDisconnect(con_default, shutdown = TRUE), add = TRUE)
  stopifnot(setting(con_default, "allow_extension_repositories") %in% c("undecided", "hosts"))
  rducksassy_load(con_default)
  stopifnot(
    identical(setting(con_default, "allow_extension_repositories"), "allowed"),
    sassy_count_fn(con_default) > 0
  )

  # Missing extension_repository_directory requires explicit home_registry = TRUE.
  con_home <- connect_with(list())
  on.exit(DBI::dbDisconnect(con_home, shutdown = TRUE), add = TRUE)
  err_home <- tryCatch(rducksassy_load(con_home), error = identity)
  stopifnot(inherits(err_home, "error"), grepl("home_registry = TRUE", conditionMessage(err_home)))

  # 'forbidden' and (on 2.0.1+) 'hosts_only' are rejected cleanly.
  con_forbid <- connect_with(rducksassy_duckdb_config(list(allow_extension_repositories = "forbidden")))
  on.exit(DBI::dbDisconnect(con_forbid, shutdown = TRUE), add = TRUE)
  err_forbid <- tryCatch(rducksassy_load(con_forbid), error = identity)
  stopifnot(inherits(err_forbid, "error"), grepl("forbidden", conditionMessage(err_forbid)))

  if (utils::packageVersion("duckdb") >= "2.0.1") {
    con_hosts <- connect_with(rducksassy_duckdb_config(list(allow_extension_repositories = "hosts_only")))
    on.exit(DBI::dbDisconnect(con_hosts, shutdown = TRUE), add = TRUE)
    err_hosts <- tryCatch(rducksassy_load(con_hosts), error = identity)
    stopifnot(inherits(err_hosts, "error"), grepl("hosts_only", conditionMessage(err_hosts)))
  }

  # Tampering with a single byte breaks signature verification.
  tmp <- tempfile("rducksassy-sig-")
  dir.create(tmp)
  on.exit(unlink(tmp, recursive = TRUE), add = TRUE)
  tampered <- file.path(tmp, "tampered.duckdb_extension")
  bytes <- readBin(bundled, "raw", n = file.size(bundled))
  bytes[[1000L]] <- xor(bytes[[1000L]], as.raw(1L))
  writeBin(bytes, tampered)
  con_sig <- connect_with(rducksassy_duckdb_config())
  on.exit(DBI::dbDisconnect(con_sig, shutdown = TRUE), add = TRUE)
  err_sig <- tryCatch(load_repo(con_sig, tampered, pub_key, FALSE), error = identity)
  stopifnot(inherits(err_sig, "error"), grepl("signature", conditionMessage(err_sig), ignore.case = TRUE))
  stopifnot(identical(staged(), character()))
})
