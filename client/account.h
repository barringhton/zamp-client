#include <winhttp.h>
#pragma comment(lib,"winhttp.lib")
// The game thread only polls. Credentials never enter the game transport.
static struct {
 volatile LONG status;
 WCHAR host[256];
 int port,signup;
 char body[416],ticket[65];
} login;
static DWORD WINAPI loginRun(void *unused){
 HINTERNET session=NULL,conn=NULL,req=NULL;
 DWORD status=0,size=sizeof(status),n=0,total=0;
 DWORD redirect=WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
 DWORD disabled=WINHTTP_DISABLE_AUTHENTICATION | WINHTTP_DISABLE_COOKIES;
 DWORD flags=wcscmp(login.host,L"127.0.0.1")==0 ? 0 : WINHTTP_FLAG_SECURE;
 session=WinHttpOpen(L"ZAMP",WINHTTP_ACCESS_TYPE_NO_PROXY,NULL,NULL,0);
 if(!session)goto done;
 WinHttpSetTimeouts(session,3500,3500,3500,7000);
 conn=WinHttpConnect(session,login.host,(INTERNET_PORT)login.port,0);
 if(!conn)goto done;
 req=WinHttpOpenRequest(conn,L"POST",L"/session",NULL,NULL,NULL,flags);
 if(!req||!WinHttpSetOption(req,WINHTTP_OPTION_REDIRECT_POLICY,&redirect,sizeof(redirect))
 ||!WinHttpSetOption(req,WINHTTP_OPTION_DISABLE_FEATURE,&disabled,sizeof(disabled)))goto done;
 n=(DWORD)strlen(login.body);
 if(!WinHttpSendRequest(req,login.signup?L"X-Register: 1\r\n":NULL,login.signup?(DWORD)-1:0,login.body,n,n,0)
 ||!WinHttpReceiveResponse(req,NULL)
 ||!WinHttpQueryHeaders(req,WINHTTP_QUERY_STATUS_CODE|WINHTTP_QUERY_FLAG_NUMBER,NULL,&status,&size,NULL))goto done;
 if(status==200){
 while(total<64&&WinHttpReadData(req,login.ticket+total,64-total,&n)&&n>0)total+=n;
 if(total!=64||strspn(login.ticket,"0123456789abcdef")!=64)status=0;
 }
done:
 if(req)WinHttpCloseHandle(req);
 if(conn)WinHttpCloseHandle(conn);
 if(session)WinHttpCloseHandle(session);
 SecureZeroMemory(login.body,sizeof(login.body));
 InterlockedExchange(&login.status,status?(LONG)status:503);
 return 0;
}
__declspec(dllexport) int __cdecl zamp_login(const char *host,int port,const char *body,int signup){
 HANDLE h;
 if(!host||!body||port<1||port>65535||strlen(body)>=sizeof(login.body)||InterlockedCompareExchange(&login.status,1,0)!=0)return 0;
 if(!MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,host,-1,login.host,256)){InterlockedExchange(&login.status,0);return 0;}
 login.port=port;login.signup=signup;
 memcpy(login.body,body,strlen(body)+1);
 h=CreateThread(NULL,0,loginRun,NULL,0,NULL);
 if(!h){SecureZeroMemory(login.body,sizeof(login.body));InterlockedExchange(&login.status,0);return 0;}
 CloseHandle(h);return 1;
}
__declspec(dllexport) int __cdecl zamp_poll(char *out){
 LONG status=InterlockedCompareExchange(&login.status,0,0);
 if(status>1){
 if(status==200)memcpy(out,login.ticket,65);
 SecureZeroMemory(login.ticket,sizeof(login.ticket));
 InterlockedExchange(&login.status,0);
 }
 return status;
}
