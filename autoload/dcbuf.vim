function! dcbuf#binary() abort
  return 'dcbuf'
endfunction

function! s:register(path) abort
  let binary = exepath(expand(a:path))
  if empty(binary)
    throw 'dcbuf: executable not found'
  endif
  if get(s:, 'registered', '') !=# binary
    call goda#register('dcbuf', binary, {'version': 3})
    let s:registered = binary
  endif
endfunction

function! dcbuf#notify(binary, id, request, token) abort
  call s:register(a:binary)
  return goda#notify('dcbuf', 'request', a:id, a:request, a:token)
endfunction

function! dcbuf#watch(binary, version, token, channels) abort
  call s:register(a:binary)
  return goda#notify('dcbuf', 'watch', a:version, a:token, a:channels)
endfunction

function! dcbuf#gateway(version, channel, id, event) abort
  call luaeval("require('dcbuf').gateway(unpack(_A))", [a:version, a:channel, a:id, a:event])
endfunction

function! dcbuf#event(id, json) abort
  call luaeval("require('dcbuf.transport').event(_A[1], _A[2])", [a:id, a:json])
endfunction
