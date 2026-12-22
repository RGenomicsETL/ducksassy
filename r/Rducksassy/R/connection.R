# Oldest DuckDB engine with signed extension repositories (CREATE EXTENSION
# REPOSITORY, INSTALL/LOAD ... FROM). Older engines (>= 1.5.6) fall back to
# direct LOAD with allow_unsigned_extensions = "true".
rducksassy_repo_min_duckdb_version <- "v2.0.0"

rducksassy_session_dir <- function(name) {
  file.path(tempdir(), "rducksassy", name)
}

rducksassy_parse_duckdb_version <- function(version, what) {
  clean <- sub("^v", "", trimws(as.character(version)))
  clean <- sub("[-+].*$", "", clean)
  if (!grepl("^[0-9]+\\.[0-9]+\\.[0-9]+$", clean)) {
    stop("Cannot parse ", what, ": ", version, call. = FALSE)
  }
  numeric_version(clean)
}

rducksassy_current_setting <- function(con, name) {
  DBI::dbGetQuery(
    con,
    paste0(
      "SELECT current_setting(",
      as.character(DBI::dbQuoteString(con, name)),
      ") AS value"
    )
  )$value[[1L]]
}

rducksassy_package_has_repositories <- function() {
  utils::packageVersion("duckdb") >= sub("^v", "", rducksassy_repo_min_duckdb_version)
}

rducksassy_engine_has_repositories <- function(con) {
  engine <- DBI::dbGetQuery(
    con,
    "SELECT library_version FROM pragma_version()"
  )$library_version[[1L]]
  rducksassy_parse_duckdb_version(engine, "DuckDB engine version") >=
    rducksassy_parse_duckdb_version(
      rducksassy_repo_min_duckdb_version,
      "minimum DuckDB repository version"
    )
}

# Follows DuckDB's ExtensionHelper::GetVersionDirectoryName(): release tags
# (any version without "-dev") use the v-prefixed library version; development
# builds use the commit source_id.
rducksassy_repository_version_dir <- function(library_version, source_id) {
  if (grepl("-dev", library_version, fixed = TRUE)) {
    source_id
  } else {
    sub("^v?", "v", library_version)
  }
}

rducksassy_bundled_extension_path <- function() {
  extension <- list.files(
    system.file("libs", package = "Rducksassy", mustWork = TRUE),
    pattern = "^ducksassy[.]duckdb_extension$",
    full.names = TRUE,
    recursive = TRUE
  )
  if (length(extension) != 1L) {
    stop("Could not locate the packaged Ducksassy extension.", call. = FALSE)
  }
  normalizePath(extension, mustWork = TRUE)
}

rducksassy_read_public_key <- function(extension_path) {
  pub_path <- file.path(dirname(extension_path), "ducksassy.pub")
  if (!file.exists(pub_path)) return(NULL)
  key <- readLines(pub_path, warn = FALSE)
  if (length(key) != 1L || !grepl("^[A-Za-z0-9+/]+=*$", key)) {
    stop("The installed Rducksassy public key is malformed: ", pub_path, call. = FALSE)
  }
  key
}

rducksassy_stage_repository <- function(con, extension_path) {
  version <- DBI::dbGetQuery(con, "SELECT library_version, source_id FROM pragma_version()")
  version_dir <- rducksassy_repository_version_dir(
    version$library_version[[1L]],
    version$source_id[[1L]]
  )
  platform <- DBI::dbGetQuery(con, "PRAGMA platform")$platform[[1L]]
  dir.create(rducksassy_session_dir(""), recursive = TRUE, showWarnings = FALSE)
  prefix <- tempfile("repository-", tmpdir = rducksassy_session_dir(""))
  target_dir <- file.path(prefix, version_dir, platform)
  if (!dir.create(target_dir, recursive = TRUE, showWarnings = FALSE) ||
      !file.copy(extension_path, file.path(target_dir, "ducksassy.duckdb_extension"))) {
    unlink(prefix, recursive = TRUE)
    stop("Failed to stage the Rducksassy extension repository under ", prefix, call. = FALSE)
  }
  normalizePath(prefix, mustWork = TRUE)
}

# duckdb-r 2.0.x classifies CREATE EXTENSION REPOSITORY as a LOAD statement
# and coerces its result row to a row count, warning "NAs introduced by coercion".
rducksassy_create_repository <- function(con, sql) {
  withCallingHandlers(
    DBI::dbExecute(con, sql),
    warning = function(w) {
      call <- conditionCall(w)
      if (identical(conditionMessage(w), "NAs introduced by coercion") &&
          is.call(call) && identical(call[[1L]], quote(duckdb_post_execute))) {
        invokeRestart("muffleWarning")
      }
    }
  )
}

rducksassy_run_cleanup <- function(steps) {
  failure <- NULL
  for (step in steps) {
    result <- tryCatch({ step(); NULL }, error = function(e) e)
    if (is.null(failure)) failure <- result
  }
  if (!is.null(failure)) stop(failure)
  invisible(NULL)
}

rducksassy_load_from_repository <- function(con, extension_path, public_key, home_registry = FALSE) {
  access <- rducksassy_current_setting(con, "allow_extension_repositories")
  # DuckDB 2.0.0 defaults to 'undecided' and 2.0.1+ defaults to 'hosts'; both
  # can transition to 'allowed' at runtime. 'hosts_only' and 'forbidden' cannot.
  if (access %in% c("forbidden", "hosts_only")) {
    stop(
      "This connection does not allow a local extension repository ",
      "(allow_extension_repositories = '", access, "'), ",
      "so Rducksassy cannot load its signed extension.",
      call. = FALSE
    )
  }
  if (!nzchar(rducksassy_current_setting(con, "extension_repository_directory")) &&
      !isTRUE(home_registry)) {
    stop(
      "This connection keeps extension repository records in ~/.duckdb/extension_repositories. ",
      "Open it with duckdb::duckdb(config = rducksassy_duckdb_config()), or pass ",
      "home_registry = TRUE to let rducksassy_load() write a temporary record there while loading.",
      call. = FALSE
    )
  }
  if (!identical(access, "allowed")) {
    DBI::dbExecute(con, "SET allow_extension_repositories = 'allowed'")
  }

  prefix <- rducksassy_stage_repository(con, extension_path)
  repository <- gsub("[^a-z0-9_]", "_", tolower(paste0("rducksassy_", basename(prefix))))
  install_dir <- file.path(rducksassy_session_dir("extensions"), repository)
  dir.create(install_dir, recursive = TRUE, showWarnings = FALSE)
  extension_directory <- rducksassy_current_setting(con, "extension_directory")
  on.exit(rducksassy_run_cleanup(list(
    function() DBI::dbExecute(con, sprintf("DROP EXTENSION REPOSITORY IF EXISTS %s", repository)),
    function() DBI::dbExecute(
      con,
      paste("SET extension_directory =", as.character(DBI::dbQuoteString(con, extension_directory)))
    ),
    function() unlink(prefix, recursive = TRUE),
    function() if (identical(.Platform$OS.type, "unix")) unlink(install_dir, recursive = TRUE)
  )), add = TRUE)

  rducksassy_create_repository(
    con,
    sprintf(
      "CREATE EXTENSION REPOSITORY %s WITH PREFIX %s USING PUBLIC KEY %s",
      repository,
      as.character(DBI::dbQuoteString(con, prefix)),
      as.character(DBI::dbQuoteString(con, public_key))
    )
  )
  DBI::dbExecute(
    con,
    paste("SET extension_directory =", as.character(DBI::dbQuoteString(con, install_dir)))
  )
  DBI::dbExecute(con, sprintf("FORCE INSTALL ducksassy FROM %s", repository))
  DBI::dbExecute(con, sprintf("LOAD ducksassy FROM %s", repository))
  invisible(con)
}

#' DuckDB configuration for loading Rducksassy
#'
#' Returns `config` with the settings required for [rducksassy_load()] to load
#' the bundled Ducksassy extension. On DuckDB 2.0.0 and later, Rducksassy loads
#' its installation-signed extension through a temporary local DuckDB extension
#' repository under [tempdir()] without enabling unsigned extensions and without
#' writing to `~/.duckdb/extension_repositories`. On DuckDB 1.5.6, it enables
#' `allow_unsigned_extensions` because extension repositories are not available.
#'
#' @param config Optional named list of additional DuckDB configuration options.
#'   User-supplied entries are preserved.
#'
#' @return A named list suitable for the `config` argument of
#'   [duckdb::duckdb()].
#' @export
#' @examples
#' driver <- duckdb::duckdb(
#'   config = rducksassy_duckdb_config(),
#'   shared_home = FALSE
#' )
#' con <- DBI::dbConnect(driver)
#' rducksassy_load(con)
#' DBI::dbDisconnect(con, shutdown = TRUE)
rducksassy_duckdb_config <- function(config = list()) {
  if (!is.list(config) ||
      (length(config) && (is.null(names(config)) || anyNA(names(config)) || !all(nzchar(names(config)))))) {
    stop("config must be a named list", call. = FALSE)
  }
  defaults <- if (rducksassy_package_has_repositories()) {
    list(
      allow_extension_repositories = "allowed",
      extension_repository_directory = rducksassy_session_dir("registry"),
      autoinstall_known_extensions = "false",
      autoload_known_extensions = "false"
    )
  } else {
    list(
      allow_unsigned_extensions = "true",
      autoinstall_known_extensions = "false",
      autoload_known_extensions = "false"
    )
  }
  c(config, defaults[setdiff(names(defaults), names(config))])
}

#' Open a DuckDB connection with Ducksassy loaded
#'
#' Creates an isolated DuckDB database handle, opens a DBI connection, and
#' loads the extension bundled with Rducksassy. On DuckDB 2.0.0 and later, the
#' installation-signed extension is verified and loaded through a temporary
#' local extension repository without enabling unsigned extensions. On DuckDB
#' 1.5.6, unsigned extension loading is enabled for the locally built extension.
#'
#' @param dbdir Database file path or `":memory:"`.
#' @param read_only Open an existing database without write access.
#' @param config Named DuckDB configuration values.
#' @param ... Additional arguments passed to [duckdb::duckdb()].
#'
#' @return A live DuckDB DBI connection. Disconnect it with
#'   `DBI::dbDisconnect(con, shutdown = TRUE)`.
#' @export
#' @examples
#' con <- rducksassy_connect()
#' DBI::dbGetQuery(con, "SELECT sassy_contains('ACGT', 'TTACGT', 0)")
#' DBI::dbDisconnect(con, shutdown = TRUE)
rducksassy_connect <- function(dbdir = ":memory:", read_only = FALSE,
                               config = list(), ...) {
  dots <- list(...)
  driver_args <- c(
    list(
      dbdir = dbdir,
      read_only = read_only,
      config = rducksassy_duckdb_config(config)
    ),
    dots
  )
  supported <- names(formals(duckdb::duckdb))
  if ("allow_extensions" %in% supported && !"allow_extensions" %in% names(dots)) {
    driver_args$allow_extensions <- TRUE
  }
  if ("shared_home" %in% supported && !"shared_home" %in% names(dots)) {
    driver_args$shared_home <- FALSE
  }
  driver <- do.call(duckdb::duckdb, driver_args)
  con <- DBI::dbConnect(driver)
  loaded <- FALSE
  on.exit({
    if (!loaded) DBI::dbDisconnect(con, shutdown = TRUE)
  }, add = TRUE)
  rducksassy_load(con)
  loaded <- TRUE
  con
}

#' Load Ducksassy into a DuckDB connection
#'
#' Loads the extension bundled with Rducksassy into an existing compatible
#' DuckDB DBI connection. On DuckDB 2.0.0 and later, the installation-signed
#' bundled extension is loaded through a temporary local extension repository
#' with signature verification enabled. On DuckDB 1.5.6, it is loaded directly
#' into a connection that allows unsigned extensions.
#'
#' @param con A DuckDB DBI connection (for example opened with
#'   `duckdb::duckdb(config = rducksassy_duckdb_config(), shared_home = FALSE)`).
#' @param extension_path Optional path to a locally built `ducksassy` extension
#'   file. When `NULL`, uses the extension bundled with Rducksassy.
#' @param home_registry `TRUE` to allow a temporary repository record below
#'   `~/.duckdb/extension_repositories` on a DuckDB 2.0+ connection opened
#'   without [rducksassy_duckdb_config()].
#'
#' @return `con`, invisibly.
#' @export
#' @examples
#' driver <- duckdb::duckdb(
#'   config = rducksassy_duckdb_config(),
#'   shared_home = FALSE
#' )
#' con <- DBI::dbConnect(driver)
#' rducksassy_load(con)
#' DBI::dbDisconnect(con, shutdown = TRUE)
rducksassy_load <- function(con, extension_path = NULL, home_registry = FALSE) {
  if (!isTRUE(home_registry) && !isFALSE(home_registry)) {
    stop("home_registry must be TRUE or FALSE", call. = FALSE)
  }
  if (is.null(extension_path)) {
    extension <- rducksassy_bundled_extension_path()
  } else {
    if (!is.character(extension_path) || length(extension_path) != 1L ||
        is.na(extension_path) || !nzchar(extension_path) || !file.exists(extension_path)) {
      stop("Could not locate the Ducksassy extension at: ", format(extension_path), call. = FALSE)
    }
    extension <- normalizePath(extension_path, mustWork = TRUE)
  }

  if (rducksassy_engine_has_repositories(con)) {
    public_key <- rducksassy_read_public_key(extension)
    if (!is.null(public_key)) {
      return(rducksassy_load_from_repository(
        con,
        extension,
        public_key,
        home_registry = home_registry
      ))
    }
  }

  DBI::dbExecute(con, paste("LOAD", DBI::dbQuoteString(con, extension)))
  invisible(con)
}
