;; Default Pillar 4 foreign guest descriptors (ADR-008)
;; Inspect plans with: lilac-ctl guest list / lilac-ctl guest plan <name>

(:name :foot-strict
 :tier :strict
 :runtime :native
 :command ("/usr/bin/foot")
 :wayland-p t
 :network-p nil
 :gpu-p nil
 :audio-p nil
 :description "Tightly sandboxed Wayland terminal (private tmpfs $HOME, no network)")

(:name :shell-strict
 :tier :strict
 :runtime :native
 :command ("/bin/sh")
 :wayland-p nil
 :network-p nil
 :gpu-p nil
 :audio-p nil
 :description "Strict bwrap sandboxed POSIX shell for verifying namespace isolation")

(:name :shell-workspace
 :tier :workspace
 :runtime :native
 :command ("/bin/sh")
 :wayland-p nil
 :network-p t
 :gpu-p t
 :audio-p t
 :rw-paths ("/tmp")
 :description "Interactive workspace bwrap sandbox with explicit /tmp grant")

(:name :native-tool
 :tier :passthrough
 :runtime :native
 :command ("/bin/sh")
 :wayland-p t
 :network-p t
 :gpu-p t
 :audio-p t
 :rt-audio-p t
 :description "Zero-bwrap passthrough runner with orthogonal cgroup2 + logd tracking")
