"""
LibreLane plugin: global routing that also writes OpenROAD's congestion report.

LibreLane's OpenROAD.GlobalRouting runs global_route without a report file, so a run that
overflows says how much but not where. This step is the same (grt_report.tcl is LibreLane's
grt.tcl plus -congestion_report_file) and leaves congestion.rpt in its step folder, which the
GDS_logs artifact carries. src/config.json's "meta" block swaps it in for OpenROAD.GlobalRouting.
"""
import os

from librelane.steps import Step
from librelane.steps.openroad import GlobalRouting

HERE = os.path.dirname(os.path.abspath(__file__))


@Step.factory.register()
class GlobalRoutingReport(GlobalRouting):
    id = "Project.GlobalRoutingReport"
    name = "Global Routing (with congestion report)"

    def get_script_path(self):
        return os.path.join(HERE, "grt_report.tcl")
