package commands

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"

	"github.com/antonmedv/expr"
	log "github.com/sirupsen/logrus"
	"github.com/spf13/cobra"

	wfv1 "github.com/argoproj/argo-workflows/v3/pkg/apis/workflow/v1alpha1"
	"github.com/argoproj/argo-workflows/v3/workflow/common"
)

func NewJobCommand() *cobra.Command {
	return &cobra.Command{
		Use: "job",
		RunE: func(cmd *cobra.Command, args []string) error {
			tmpl := &wfv1.Template{}
			if err := json.Unmarshal([]byte(os.Getenv(common.EnvVarTemplate)), tmpl); err != nil {
				return err
			}
			job := tmpl.Job
			steps := job.Steps
			failure := false
			for i, s := range steps {
				log := log.WithField("step", i)
				if err := os.WriteFile(os.Getenv(common.EnvVarProgressFile), []byte(fmt.Sprintf("%d/%d", i, len(steps))), os.ModePerm); err != nil {
					return err
				}
				v, err := expr.Eval(s.GetIf(), map[string]interface{}{
					"success": func() bool { return !failure },
					"failure": func() bool { return failure },
					"always":  func() bool { return true },
				})
				if err != nil {
					return err
				}
				if v.(bool) {
					log.Info("running step")
					cmd := exec.Command("sh", "-c", s.Run)
					cmd.Stdin = os.Stdin
					cmd.Stdout = os.Stdout
					cmd.Stderr = os.Stderr
					err := cmd.Run()
					log.WithError(err).Info("step complete")
					failure = failure || err != nil
				} else {
					log.Info("skipped step")
				}
			}
			if failure {
				return fmt.Errorf("failure")
			}
			return nil
		},
	}
}
