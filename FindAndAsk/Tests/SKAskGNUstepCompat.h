//
//  SKAskGNUstepCompat.h
//  Skim - Find and Ask
//
//  Force-included (clang -include) by Tests/Makefile on Linux only. Fills in
//  Apple Foundation macros that gnustep-base lacks or defines differently,
//  so pure Foundation files compile unchanged with GNUstep. Never used in
//  the Xcode build.
//

#ifndef SKASK_GNUSTEP_COMPAT_H
#define SKASK_GNUSTEP_COMPAT_H

#ifdef __OBJC__
#import <Foundation/Foundation.h>
#endif

// gnustep-base defines NS_UNAVAILABLE as nothing; Apple makes it an error to
// call the method, and clang then does not ask for its implementation.
#undef NS_UNAVAILABLE
#define NS_UNAVAILABLE __attribute__((unavailable))

#ifndef NS_ERROR_ENUM
#define NS_ERROR_ENUM(_domain, _name) NS_ENUM(NSInteger, _name)
#endif
#ifndef NS_CLOSED_ENUM
#define NS_CLOSED_ENUM(_type, _name) NS_ENUM(_type, _name)
#endif
#ifndef NS_TYPED_ENUM
#define NS_TYPED_ENUM
#endif
#ifndef NS_TYPED_EXTENSIBLE_ENUM
#define NS_TYPED_EXTENSIBLE_ENUM
#endif
#ifndef NS_STRING_ENUM
#define NS_STRING_ENUM
#endif
#ifndef NS_EXTENSIBLE_STRING_ENUM
#define NS_EXTENSIBLE_STRING_ENUM
#endif
#ifndef NS_REQUIRES_SUPER
#define NS_REQUIRES_SUPER __attribute__((objc_requires_super))
#endif
#ifndef NS_SWIFT_UNAVAILABLE
#define NS_SWIFT_UNAVAILABLE(_msg)
#endif
#ifndef NS_REFINED_FOR_SWIFT
#define NS_REFINED_FOR_SWIFT
#endif
#ifndef NS_SWIFT_NOTHROW
#define NS_SWIFT_NOTHROW
#endif
// Same bodies as libdispatch's os/generic_unix_base.h, so no redefinition clash.
#ifndef API_AVAILABLE
#define API_AVAILABLE(...)
#endif
#ifndef API_UNAVAILABLE
#define API_UNAVAILABLE(...)
#endif
#ifndef API_DEPRECATED
#define API_DEPRECATED(...)
#endif

#endif
