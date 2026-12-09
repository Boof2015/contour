#include "setup.h"
#include <shellapi.h>
#include <wrl/wrappers/corewrappers.h>
#include <algorithm>

namespace contour::app {
namespace {
std::wstring quote(std::wstring_view value) {
    if (value.find_first_of(L"\"\r\n")!=value.npos || value.find(L'\0')!=value.npos) { throw std::invalid_argument("Invalid setup path"); }
    // These are file paths, endpoint IDs and fixed words, never a shell command.
    return L"\""+std::wstring(value)+L"\"";
}
std::filesystem::path powershell() {
    wchar_t system[MAX_PATH]{};
    const auto n=GetSystemDirectoryW(system,MAX_PATH);
    if (!n || n>=MAX_PATH) { throw std::runtime_error("Cannot find Windows setup host"); }
    return std::filesystem::path(system)/L"WindowsPowerShell/v1.0/powershell.exe";
}
struct InspectionPipe {
    Microsoft::WRL::Wrappers::FileHandle reader,writer;
    explicit InspectionPipe(SECURITY_ATTRIBUTES& security) {
        HANDLE read=nullptr,write=nullptr;
        if (!CreatePipe(&read,&write,&security,0)) { throw std::runtime_error("Cannot open setup inspection pipe"); }
        reader.Attach(read);
        writer.Attach(write);
        if (!SetHandleInformation(read,HANDLE_FLAG_INHERIT,0)) { throw std::runtime_error("Cannot protect setup pipe"); }
    }
};

// Read the bytes currently available, including any beyond the retention limit.
// Taking a snapshot lets the UI thread poll the other pipe and check the timeout.
bool drain_pipe(HANDLE pipe,std::string& text,std::size_t limit) {
    DWORD available=0;
    if (!PeekNamedPipe(pipe,nullptr,0,nullptr,&available,nullptr)) { return false; }
    bool truncated=false;
    while (available) {
        char buffer[4096];
        DWORD read=0;
        if (!ReadFile(pipe,buffer,std::min<DWORD>(available,sizeof(buffer)),&read,nullptr) || !read) { break; }
        const auto keep=std::min<std::size_t>(read,limit-text.size());
        text.append(buffer,keep);
        if (keep<read) { truncated=true; }
        available-=read;
    }
    return truncated;
}

std::string inspection_diagnostic(const std::string& bytes,bool truncated) {
    // A native error or the 4 KiB cutoff may leave an invalid UTF-8 sequence.
    std::wstring message(bytes.size(),L'\0');
    if (!bytes.empty()) {
        const auto size=static_cast<int>(bytes.size());
        message.resize(MultiByteToWideChar(CP_UTF8,0,bytes.data(),size,message.data(),size));
        const auto end=message.find_last_not_of(L" \t\r\n");
        message.resize(end==message.npos ? 0 : end+1);
    }
    if (truncated) { message+=L"\n[Diagnostic output truncated]"; }
    return utf8(message);
}
}
bool valid_setup_endpoint(std::wstring_view endpoint) {
    constexpr std::wstring_view prefix=L"{0.0.0.00000000}.";
    if (!endpoint.starts_with(prefix) || endpoint.size()!=prefix.size()+38) { return false; }
    const auto id=endpoint.substr(prefix.size());
    if (id.front()!=L'{' || id.back()!=L'}') { return false; }
    for (std::size_t i=1;i<37;++i) {
        if (i==9 || i==14 || i==19 || i==24) { if (id[i]!=L'-') { return false; } }
        else if (!((id[i]>=L'0' && id[i]<=L'9') || (id[i]>=L'a' && id[i]<=L'f') || (id[i]>=L'A' && id[i]<=L'F'))) { return false; }
    }
    return true;
}
std::wstring setup_arguments(const std::filesystem::path& script,std::wstring_view endpoint,std::string_view action) {
    if (!valid_setup_endpoint(endpoint)) { throw std::invalid_argument("Select an available Windows playback output"); }
    if (action!="Inspect" && action!="Install" && action!="Remove" && action!="Update" && action!="RecoverUpdate") { throw std::invalid_argument("Unknown setup action"); }
    return L"-NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "+quote(script.wstring())+
        L" -Action "+wide(action)+L" -EndpointId "+quote(endpoint);
}
bool setup_action_allowed(const Json& report,std::string_view endpoint,std::string_view action) {
    if (report.value("busy",false) || report.value("endpoint",std::string{})!=endpoint) { return false; }
    return (action=="Install" && report.value("canInstall",false)) || (action=="Remove" && report.value("canRemove",false)) ||
        (action=="Update" && report.value("canUpdate",false)) || (action=="RecoverUpdate" && report.value("canRecoverUpdate",false));
}
DeviceSetup::~DeviceSetup() {
    // Never terminate an elevated mutation. Normal close is guarded while it
    // runs; a process crash leaves its protected journals available on reopen.
    if (process_ && inspecting_) { TerminateProcess(process_,1); }
    close_process();
}
void DeviceSetup::close_process() {
    if (process_) { CloseHandle(process_); process_=nullptr; }
    if (output_) { CloseHandle(output_); output_=nullptr; }
    if (error_output_) { CloseHandle(error_output_); error_output_=nullptr; }
}
void DeviceSetup::failed(const std::string& detail) {
    finish_report({{"endpoint",utf8(endpoint_)},{"state","blocked"},{"detail",detail},{"canInstall",false},{"canRemove",false}});
}
void DeviceSetup::finish_report(Json report) {
    const auto diagnostic=inspection_diagnostic(error_text_,error_truncated_);
    if (!diagnostic.empty()) { report["inspectionDiagnostic"]=diagnostic; }
    report["busy"]=false;
    report["notice"]=notice_;
    state_=std::move(report);
    reports_[endpoint_]=state_;
}
void DeviceSetup::inspect() {
    text_.clear();
    error_text_.clear();
    error_truncated_=false;
    const auto exe=powershell();
    auto command=quote(exe.wstring())+L" "+setup_arguments(directory_/L"setup/contour-setup.ps1",endpoint_,"Inspect");
    SECURITY_ATTRIBUTES security{sizeof(SECURITY_ATTRIBUTES),nullptr,TRUE};
    InspectionPipe output(security),errors(security);
    STARTUPINFOW startup{}; startup.cb=sizeof(startup); startup.dwFlags=STARTF_USESTDHANDLES;
    startup.hStdOutput=output.writer.Get(); startup.hStdError=errors.writer.Get();
    startup.hStdInput=CreateFileW(L"NUL",GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_WRITE,&security,OPEN_EXISTING,0,nullptr);
    PROCESS_INFORMATION child{};
    const bool ok=CreateProcessW(exe.c_str(),command.data(),nullptr,nullptr,TRUE,CREATE_NO_WINDOW,nullptr,directory_.c_str(),&startup,&child)!=FALSE;
    if (startup.hStdInput!=INVALID_HANDLE_VALUE) { CloseHandle(startup.hStdInput); }
    if (!ok) { throw std::runtime_error("Cannot start device inspection"); }
    output_=output.reader.Detach(); error_output_=errors.reader.Detach();
    process_=child.hProcess; CloseHandle(child.hThread); inspecting_=true; started_=GetTickCount64();
    state_={{"endpoint",utf8(endpoint_)},{"state","checking"},{"detail","Checking this output..."},
        {"busy",true},{"canInstall",false},{"canRemove",false},{"notice",notice_}};
}
Json DeviceSetup::request(HWND owner,std::wstring endpoint,std::string action) {
    if (busy()) { throw std::runtime_error("Wait for device setup to finish"); }
    const auto script=directory_/L"setup/contour-setup.ps1";
    const auto arguments=setup_arguments(script,endpoint,action);
    if (!std::filesystem::is_regular_file(script)) { throw std::runtime_error("Installation files are missing. Download Contour again"); }
    const auto reviewed=reports_.find(endpoint);
    if (action!="Inspect" && (reviewed==reports_.end() || !setup_action_allowed(reviewed->second,utf8(endpoint),action))) { throw std::runtime_error("Check this device before changing the Contour installation"); }
    if (action!="Inspect") { state_=reviewed->second; }
    endpoint_=std::move(endpoint); notice_.clear();
    if (action=="Inspect") { inspect(); return state_; }
    const auto exe=powershell();
    SHELLEXECUTEINFOW info{}; info.cbSize=sizeof(info); info.hwnd=owner;
    info.fMask=SEE_MASK_NOCLOSEPROCESS|SEE_MASK_FLAG_NO_UI; info.lpVerb=L"runas";
    info.lpFile=exe.c_str(); info.lpParameters=arguments.c_str(); info.lpDirectory=directory_.c_str(); info.nShow=SW_HIDE;
    if (!ShellExecuteExW(&info)) {
        if (GetLastError()==ERROR_CANCELLED) { state_["notice"]="Administrator approval was cancelled. No changes were made."; return state_; }
        throw std::runtime_error("Windows could not start elevated device setup");
    }
    if (!info.hProcess) { throw std::runtime_error("Windows did not return the setup process"); }
    process_=info.hProcess; inspecting_=false; started_=GetTickCount64();
    state_["busy"]=true; state_["state"]=action=="Install" ? "installing" : action=="Remove" ? "removing" : action=="Update" ? "updating" : "recovering";
    state_["detail"]=action=="Install" ? "Installing Contour..." : action=="Remove" ? "Uninstalling Contour..." : action=="Update" ? "Updating the audio engine..." : "Recovering the previous audio engine...";
    state_["canInstall"]=false; state_["canRemove"]=false; state_["canUpdate"]=false;state_["canRecoverUpdate"]=false; state_["notice"]="";
    return state_;
}
bool DeviceSetup::poll() {
    if (!process_) { return false; }
    const auto drain=[&]() {
        if (drain_pipe(error_output_,error_text_,4096)) { error_truncated_=true; }
        return !drain_pipe(output_,text_,65536);
    };
    if (inspecting_) {
        if (!drain()) { TerminateProcess(process_,1); close_process(); failed("Device inspection returned an oversized report"); return true; }
        if (GetTickCount64()-started_>60000) { TerminateProcess(process_,1); close_process(); failed("Device inspection timed out. Try checking the output again."); return true; }
    }
    if (WaitForSingleObject(process_,0)!=WAIT_OBJECT_0) { return false; }
    // The child may have written its last bytes between PeekNamedPipe and exit.
    if (inspecting_ && !drain()) { close_process(); failed("Device inspection returned an oversized report"); return true; }
    DWORD code=1; GetExitCodeProcess(process_,&code); close_process();
    if (!inspecting_) {
        notice_=code==0 ? "" : "The operation did not finish successfully. Review the output status below; recovery may be needed.";
        try { inspect(); } catch (const std::exception& e) { failed(e.what()); }
        return true;
    }
    auto report=Json::parse(text_,nullptr,false);
    if (!report.contains("endpoint") || report["endpoint"]!=utf8(endpoint_) ||
        !report["canInstall"].is_boolean() || !report["canRemove"].is_boolean()) {
        failed("Device inspection returned no usable setup report (exit code "+std::to_string(code)+").");
    } else {
        if (code!=0) { report["canInstall"]=false; report["canRemove"]=false;report["canUpdate"]=false;report["canRecoverUpdate"]=false; }
        finish_report(std::move(report));
    }
    return true;
}
}
