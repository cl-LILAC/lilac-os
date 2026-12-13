(:id "gen-bad"
 :command ("/bin/sh" "-c" "echo demo-app-gen-bad-crashing; exit 77")
 :description "Deliberately broken trial generation to verify PID 1 automatic rollback"
 :created-at 2
 :metadata (:kind :broken-trial))
