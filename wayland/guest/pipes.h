// pipes.h: what guid.cpp runs over.
// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include "guid.h"

Pipe *vchan_pipe();                             // vchan.cpp, only in a build with WITH_VCHAN
Grants *vchan_grants();
std::string vchan_layout();
Pipe *tcp_pipe(int port);                       // tcp.cpp, for tests
Grants *tcp_grants(Pipe &);
