destination <- file.path(Sys.getenv("R_PACKAGE_DIR"), "libs", Sys.getenv("R_ARCH"))
dir.create(destination, recursive = TRUE, showWarnings = FALSE)
for (artifact in c("ducksassy.duckdb_extension", "ducksassy.pub")) {
  if (!file.copy(artifact, destination, overwrite = TRUE)) {
    stop("Could not install ", artifact)
  }
}
