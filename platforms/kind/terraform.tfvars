# This machine: Docker lives on a 5400rpm HDD -> keep container storage in RAM.
ram_disk = true
# This machine gets 403 from istio-release.storage.googleapis.com: use the charts
# helm cached from an earlier install (or copy them there from the Istio release tarball).
istio_chart_dir = "~/.cache/helm/repository"
