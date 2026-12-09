#include "setup.h"
#include <iostream>

using namespace contour::app;
void require(bool ok,const char* reason) { if (!ok) { throw std::runtime_error(reason); } }
void inspection_reports(const std::filesystem::path& fixture) {
    DeviceSetup setup(fixture);
    const auto inspect=[&](wchar_t scenario) {
        std::wstring endpoint=L"{0.0.0.00000000}.{00000000-0000-0000-0000-000000000000}";
        endpoint[endpoint.size()-2]=scenario;
        setup.request(nullptr,endpoint,"Inspect");
        const auto started=GetTickCount64();
        while (!setup.poll()) {
            require(GetTickCount64()-started<15000,"Fixture inspection stalled");
            Sleep(5);
        }
        return setup.state();
    };
    auto report=inspect(L'1');
    require(report.at("state")=="available" && report.at("canInstall")==true && report.at("inspectionDiagnostic")=="Native helper warning",
        "Warning on stderr invalidated a successful inspection");
    report=inspect(L'2');
    require(report.at("state")=="blocked" && report.at("reason")=="inspection_failed" && report.at("detail")=="Cannot inspect this output." &&
        report.at("inspectionDiagnostic")=="Native helper failed (0x80070005)","Lost the report or its native error");
    for (const char* action : {"canInstall","canRemove","canUpdate","canRecoverUpdate"}) {
        require(report.at(action)==false,"A nonzero inspection exit allowed setup changes");
    }
    report=inspect(L'3');
    require(report.at("state")=="blocked" && report.at("detail")=="Device inspection returned no usable setup report (exit code 8)." &&
        report.at("inspectionDiagnostic")=="Report generation failed","Malformed stdout hid the failure");
    report=inspect(L'4');
    require(report.at("state")=="blocked" && report.at("detail")=="Device inspection returned no usable setup report (exit code 9)." &&
        report.at("inspectionDiagnostic")=="Script load failed","Empty stdout hid the failure");
    report=inspect(L'5');
    const auto diagnostic=report.at("inspectionDiagnostic").get<std::string>();
    require(report.at("canInstall")==true && diagnostic.starts_with(std::string(4095,'d')) &&
        diagnostic.ends_with("[Diagnostic output truncated]") && diagnostic.size()<4200,"Large stderr blocked or corrupted the inspection");
    require(!report.dump().empty(),"Truncated stderr could not be sent to the editor");
    report=inspect(L'6');
    require(report.at("state")=="blocked" && report.at("detail")=="Device inspection returned an oversized report","Lost the stdout limit");
    report=inspect(L'7');
    require(report.at("state")=="blocked" && report.at("canInstall")==false,"Accepted a report for the wrong endpoint");
    report=inspect(L'0');
    require(report.at("canInstall")==true && !report.contains("inspectionDiagnostic"),"Retried inspection kept stale stderr");
}
int main(int argc,char** argv) {
    try {
        const std::wstring endpoint=L"{0.0.0.00000000}.{d673b998-8476-4faa-af56-e3eec4688246}";
        require(valid_setup_endpoint(endpoint),"Valid playback endpoint rejected");
        for (const auto& invalid : {L"",L"contour-offline-stereo",L"{0.0.1.00000000}.{d673b998-8476-4faa-af56-e3eec4688246}",
            L"{0.0.0.00000000}.{d673b998-8476-4faa-af56-e3eec468824Z}",L"output\" -Action Remove"}) {
            require(!valid_setup_endpoint(invalid),"Unsafe or non-playback endpoint accepted");
        }
        const auto args=setup_arguments(L"C:\\Program Files\\Contour\\setup\\contour-setup.ps1",endpoint,"Inspect");
        require(args.find(L"-File \"C:\\Program Files\\Contour\\setup\\contour-setup.ps1\"")!=args.npos,"Spaced path was not quoted");
        bool rejected=false;
        try { setup_arguments(L"anything",endpoint,"Install -Command evil"); } catch (...) { rejected=true; }
        require(rejected,"Unknown action accepted");
        Json report={{"endpoint",utf8(endpoint)},{"busy",false},{"canInstall",true},{"canRemove",false}};
        require(setup_action_allowed(report,utf8(endpoint),"Install"),"Reviewed install rejected");
        require(!setup_action_allowed(report,"different endpoint","Install"),"Review carried across output change");
        require(!setup_action_allowed(report,utf8(endpoint),"Remove"),"Unreviewed removal accepted");
        require(!setup_action_allowed(report,utf8(endpoint),"Update"),"Unreviewed engine update accepted");
        report["canUpdate"]=true;require(setup_action_allowed(report,utf8(endpoint),"Update"),"Reviewed engine update rejected");
        require(!setup_action_allowed(report,"another endpoint","Update"),"Engine update review carried across endpoints");
        report["canRecoverUpdate"]=true;require(setup_action_allowed(report,utf8(endpoint),"RecoverUpdate"),"Reviewed recovery rejected");
        require(setup_arguments(L"setup.ps1",endpoint,"Update").find(L"-Action Update")!=std::wstring::npos,"Missing fixed update action");
        report["busy"]=true;
        require(!setup_action_allowed(report,utf8(endpoint),"Install"),"Concurrent setup accepted");
        require(!setup_action_allowed(report,utf8(endpoint),"Update"),"Concurrent engine update accepted");
        require(argc==2,"Expected the inspection fixture directory");
        inspection_reports(argv[1]);
        std::cout<<"PASS setup boundary: playback identities, fixed actions, quoting, stale review, busy guard\n";
        return 0;
    } catch (const std::exception& e) { std::cerr<<e.what()<<'\n'; return 1; }
}
